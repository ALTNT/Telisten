import Foundation
import Combine
import Network
#if os(iOS)
import CoreLocation
import NetworkExtension
#endif

@MainActor
final class TelegramProxyController: NSObject, ObservableObject {
    @Published private(set) var configuration: TelegramProxyConfiguration
    @Published private(set) var currentSSID: String?
    @Published private(set) var isWiFi = false
    @Published private(set) var status = localizedUI("Checking network…")
    @Published private(set) var errorMessage: String?
    @Published private(set) var wifiDetectionMessage: String?
    @Published private(set) var isTestingProxy = false
    @Published private(set) var proxyTestResult: String?
    private let telegram: TelegramService
    private let keychain: KeychainStore
    private let monitor = NWPathMonitor()
    private var started = false
    private var refreshRevision = 0
    private var lastProxyDiagnostic: String?
    private var wifiNetworkState = WiFiProxyNetworkState()
    private var localInterface: NWInterface.InterfaceType? {
        // The path callback can still be queued when the app resumes.
        let path = monitor.currentPath
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.wiredEthernet) { return .wiredEthernet }
        // A VPN can hide the underlying Wi-Fi interface on the default path.
        if path.usesInterfaceType(.other), !path.usesInterfaceType(.cellular),
           path.availableInterfaces.contains(where: { $0.type == .wifi }) {
            return .wifi
        }
        return nil
    }
    private var localNetworkState = LocalProxyNetworkState()
    private var localProbe: TelegramProxyTCPProbe?
    private var localCheckTask: Task<Void, Never>?
    private var pollingTask: Task<Void, Never>?
    #if os(iOS)
    private let locationManager = CLLocationManager()
    private var pendingWiFiAuthorization = false
    private var lastWiFiDiagnostic: String?

    #endif

    init(telegram: TelegramService, keychain: KeychainStore) {
        self.telegram = telegram
        self.keychain = keychain
        configuration = keychain.loadTelegramProxyConfiguration() ?? TelegramProxyConfiguration()
        super.init()
        #if os(iOS)
        locationManager.delegate = self
        #endif
    }

    func start() async {
        guard !started else { return }
        started = true
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.usesInterfaceType(.wifi)
            let networkType = Self.tdlibNetworkType(for: path)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isWiFi = wifi
                if !wifi {
                    _ = self.wifiNetworkState.update(isWiFi: false, ssid: nil, canReadSSID: true)
                }
                await self.telegram.updateSystemNetworkType(networkType)
                await self.refresh()
            }
        }
        monitor.start(queue: DispatchQueue(label: "Telisten.proxy-network"))
        if monitor.currentPath.status == .satisfied {
            await telegram.updateSystemNetworkType(Self.tdlibNetworkType(for: monitor.currentPath))
        }
        // Path updates can omit a change between two Wi-Fi access points.
        pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { return }
                if self.configuration.mode == .automatic || self.configuration.mode == .localNetwork {
                    await self.refresh(retryLocalProxy: false)
                }
                // Fixed SOCKS5 routes can stall too, even without a path change.
                await self.telegram.checkSOCKS5Connection()
            }
        }
        await refresh()
    }

    nonisolated private static func tdlibNetworkType(for path: NWPath) -> TelegramService.SystemNetworkType {
        guard path.status == .satisfied else { return .none }
        if path.usesInterfaceType(.wifi) { return .wifi }
        if path.usesInterfaceType(.cellular) { return .cellular }
        return .other
    }

    func save(_ value: TelegramProxyConfiguration) async -> Bool {
        guard value.isValid else {
            errorMessage = value.mode == .web
                ? localizedUI("Enter a valid WEB proxy domain, optional path, and secret.")
                : localizedUI("Check proxy hosts, ports (1–65535), and unique Wi-Fi names.")
            return false
        }
        guard keychain.saveTelegramProxyConfiguration(value) else {
            errorMessage = localizedUI("Could not save proxy settings in Keychain.")
            return false
        }
        let unchanged = configuration == value
        configuration = value
        proxyTestResult = nil
        await refresh()
        if unchanged {
            await telegram.reconnectIfConnecting(reason: "proxy_selected")
        }
        return true
    }

    func latency(for value: TelegramProxyConfiguration) async throws -> Double {
        try await telegram.measureProxyLatency(value)
    }

    func connectionPreview(for value: TelegramProxyConfiguration) async -> String? {
        if await telegram.isConnectedThrough(value) { return localizedUI("Connected to Telegram") }
        // A TCP connection only confirms that the endpoint answers. Keep it
        // separate from the end-to-end Telegram latency and send no credentials.
        let endpoint: SOCKS5ProxyConfiguration
        switch value.mode {
        case .proxy:
            guard let proxy = value.fixedProxy else { return nil }
            endpoint = proxy
        case .web:
            guard let proxy = value.webProxy else { return nil }
            endpoint = SOCKS5ProxyConfiguration(server: proxy.normalized.server, port: "443")
        default: return nil
        }
        guard !Task.isCancelled, let probe = try? TelegramProxyTCPProbe(proxy: endpoint) else { return nil }
        let start = ContinuousClock.now
        do {
            try await withTaskCancellationHandler {
                try await probe.run()
            } onCancel: {
                Task { @MainActor in probe.cancel() }
            }
            let duration = start.duration(to: .now).components
            let milliseconds = Double(duration.seconds) * 1000 + Double(duration.attoseconds) / 1e15
            return String(format: "TCP %.0f ms", milliseconds)
        } catch {
            return nil
        }
    }

    func testSavedProxy() async {
        guard !isTestingProxy else { return }
        if configuration.mode == .web, let proxy = configuration.webProxy {
            isTestingProxy = true
            defer { isTestingProxy = false }
            proxyTestResult = localizedUI("Testing the WEB proxy and Telegram connection…")
            do {
                try await telegram.testConnectionWebProxy(proxy)
                proxyTestResult = localizedUI("WEB proxy and Telegram connection succeeded.")
            } catch {
                proxyTestResult = UserFacingError.message(for: error)
            }
            return
        }
        let selected = configuration.mode == .localNetwork
            ? configuration.proxy.normalized
            : configuration.selectedProxy(isWiFi: isWiFi || wifiNetworkState.ssid != nil, ssid: wifiNetworkState.ssid)
        guard let proxy = selected else {
            proxyTestResult = localizedUI("No SOCKS5 proxy is selected for this network. Save a fixed proxy or a matching Wi-Fi rule first.")
            return
        }
        isTestingProxy = true
        defer { isTestingProxy = false }
        proxyTestResult = localizedUI("Testing connection to the proxy…")
        var stage = "tcp"
        do {
            PlaybackDiagnostics.log("proxy_device_test_start target=\(proxy.server):\(proxy.port)")
            try await TelegramProxyTCPProbe(proxy: proxy).run()
            PlaybackDiagnostics.log("proxy_device_tcp_ready")
            stage = "telegram"
            proxyTestResult = localizedUI("Proxy TCP connected. Checking Telegram latency…")
            try await telegram.testConnectionProxy(proxy)
            proxyTestResult = localizedUI("SOCKS5 and Telegram connection succeeded.")
        } catch {
            PlaybackDiagnostics.log("proxy_device_test_failed stage=\(stage)", error: error)
            let format = stage == "tcp" ? "Connection to the proxy failed: %@" : "TCP connected, but the Telegram latency probe failed: %@"
            proxyTestResult = String(format: localizedUI(format), localizedUI(error.localizedDescription))
        }
    }

    func requestWiFiAccess() {
        #if os(iOS)
        pendingWiFiAuthorization = true
        PlaybackDiagnostics.log("proxy_wifi_authorization_requested authorization=\(locationManager.authorizationStatus.rawValue) accuracy=\(locationManager.accuracyAuthorization.rawValue)")
        if locationManager.authorizationStatus == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else {
            completeWiFiAuthorization()
        }
        #else
        Task { await refresh() }
        #endif
    }

    #if os(iOS)
    private func completeWiFiAuthorization() {
        let authorized = locationManager.authorizationStatus == .authorizedWhenInUse
            || locationManager.authorizationStatus == .authorizedAlways
        // The initial location prompt is asynchronous. Request precise access
        // after it completes, rather than only on a second button press.
        if pendingWiFiAuthorization, authorized {
            pendingWiFiAuthorization = false
            if locationManager.accuracyAuthorization == .reducedAccuracy {
                locationManager.requestTemporaryFullAccuracyAuthorization(withPurposeKey: "WiFiProxy") { error in
                    if let error { PlaybackDiagnostics.log("proxy_wifi_precise_authorization_failed", error: error) }
                    Task { @MainActor [weak self] in await self?.refresh() }
                }
                return
            }
        } else if locationManager.authorizationStatus != .notDetermined {
            pendingWiFiAuthorization = false
        }
        Task { await refresh() }
    }
    #endif

    func refresh() async {
        await refresh(retryLocalProxy: true)
    }

    private func refresh(retryLocalProxy: Bool) async {
        // A periodic poll must not cancel a foreground check or its pending retry.
        if !retryLocalProxy, localCheckTask != nil { return }
        refreshRevision += 1
        let revision = refreshRevision
        localCheckTask?.cancel()
        localCheckTask = nil
        localProbe?.cancel()
        localProbe = nil
        if configuration.mode == .localNetwork {
            currentSSID = nil
            wifiDetectionMessage = nil
            wifiNetworkState = WiFiProxyNetworkState()
            let proxy = configuration.proxy.normalized
            let localInterface = self.localInterface
            if localInterface == nil || localNetworkState.activeProxy != proxy {
                localNetworkState = LocalProxyNetworkState()
            }
            // Startup and foreground recovery can use system routing while the LAN is checked.
            localCheckTask = Task { [weak self] in
                defer {
                    if !Task.isCancelled { self?.localCheckTask = nil }
                }
                if let localInterface {
                    await self?.checkLocalProxy(proxy, interface: localInterface, revision: revision)
                }
                // Wi-Fi or the proxy may still be waking up. Retry once without
                // delaying system routing or doubling the regular polling rate.
                guard retryLocalProxy, self?.refreshRevision == revision,
                      self?.localNetworkState.activeProxy == nil else { return }
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return }
                guard let self, self.refreshRevision == revision, let interface = self.localInterface else { return }
                await self.checkLocalProxy(proxy, interface: interface, revision: revision)
            }
            await applyProxy(localNetworkState.activeProxy, routingSSID: nil, revision: revision)
            return
        }
        localNetworkState = LocalProxyNetworkState()
        var ssid: String?
        #if os(iOS)
        ssid = await withCheckedContinuation { continuation in
            NEHotspotNetwork.fetchCurrent { network in
                continuation.resume(returning: network?.ssid)
            }
        }
        #endif
        guard revision == refreshRevision else { return }
        currentSSID = ssid
        var canReadSSID = false
        #if os(iOS)
        canReadSSID = (locationManager.authorizationStatus == .authorizedWhenInUse
            || locationManager.authorizationStatus == .authorizedAlways)
            && locationManager.accuracyAuthorization == .fullAccuracy
        #endif
        let routingSSID = wifiNetworkState.update(isWiFi: isWiFi, ssid: ssid, canReadSSID: canReadSSID)
        #if os(iOS)
        if ssid != nil {
            wifiDetectionMessage = nil
        } else if routingSSID != nil {
            wifiDetectionMessage = localizedUI("Wi-Fi name is temporarily unavailable. Keeping the last verified Wi-Fi rule until the network can be identified.")
        } else {
            switch locationManager.authorizationStatus {
            case .notDetermined:
                wifiDetectionMessage = localizedUI("Allow location access to read the current Wi-Fi name.")
            case .denied, .restricted:
                wifiDetectionMessage = localizedUI("Location access is denied or restricted. Enable it in iOS Settings to detect Wi-Fi.")
            default:
                wifiDetectionMessage = locationManager.accuracyAuthorization == .reducedAccuracy
                    ? localizedUI("Precise location is off. Allow precise location to detect Wi-Fi.")
                    : localizedUI("iOS returned no Wi-Fi name. Check the Wi-Fi connection, Location Services, and the installed app’s Wi-Fi entitlement.")
            }
        }
        // Log permission states, never the SSID or credentials.
        let diagnostic = "pathWiFi=\(isWiFi) ssidAvailable=\(ssid != nil) authorization=\(locationManager.authorizationStatus.rawValue) accuracy=\(locationManager.accuracyAuthorization.rawValue)"
        if diagnostic != lastWiFiDiagnostic {
            PlaybackDiagnostics.log("proxy_wifi_detection \(diagnostic)")
            lastWiFiDiagnostic = diagnostic
        }
        #endif
        // A VPN can expose a different default path while Wi-Fi is connected.
        let proxy = configuration.selectedProxy(isWiFi: isWiFi || routingSSID != nil, ssid: routingSSID)
        await applyProxy(proxy, routingSSID: routingSSID, revision: revision)
    }

    private func checkLocalProxy(_ proxy: SOCKS5ProxyConfiguration, interface: NWInterface.InterfaceType, revision: Int) async {
        guard revision == refreshRevision else { return }
        let previous = localNetworkState.activeProxy
        // Confirm a failure on the active proxy immediately instead of waiting for the next poll.
        let attempts = previous == nil ? 1 : 2
        for _ in 0..<attempts {
            guard let probe = try? TelegramProxyTCPProbe(proxy: proxy, localInterface: interface) else { return }
            localProbe = probe
            let available: Bool
            do {
                try await probe.run()
                available = true
                if previous == nil { PlaybackDiagnostics.log("proxy_lan_handshake_ready") }
            } catch {
                guard revision == refreshRevision, !Task.isCancelled else { return }
                PlaybackDiagnostics.log("proxy_lan_handshake_failed", error: error)
                available = false
            }
            guard revision == refreshRevision else { return }
            localProbe = nil
            localNetworkState.update(proxy: proxy, available: available)
            if available || localNetworkState.activeProxy == nil { break }
        }
        guard previous != localNetworkState.activeProxy else { return }
        // A late status update from the initial route must not overwrite this switch.
        refreshRevision += 1
        await applyProxy(localNetworkState.activeProxy, routingSSID: nil, revision: refreshRevision)
    }

    private func applyProxy(_ proxy: SOCKS5ProxyConfiguration?, routingSSID: String?, revision: Int) async {
        let webProxy = configuration.mode == .web ? configuration.webProxy?.normalized : nil
        let target = configuration.mode == .web ? "WEB" : proxy.map { "SOCKS5 \($0.server):\($0.port)" } ?? "direct"
        let selection = "mode=\(configuration.mode.rawValue) rules=\(configuration.wifiRules.count) matchedWiFi=\(routingSSID.map { name in configuration.wifiRules.contains { $0.ssid == name } } ?? false) ssidRetained=\(currentSSID == nil && routingSSID != nil) target=\(target)"
        if selection != lastProxyDiagnostic {
            PlaybackDiagnostics.log("proxy_configuration_selected \(selection)")
            lastProxyDiagnostic = selection
        }
        do {
            let applied: Bool
            if configuration.mode == .web {
                guard let webProxy else {
                    throw TelegramService.ServiceError.telegram(localizedUI("Invalid WEB proxy settings."))
                }
                try await telegram.setConnectionWebProxy(webProxy)
                applied = await telegram.connectionWebProxyIsApplied(webProxy)
            } else {
                try await telegram.setConnectionProxy(proxy)
                applied = await telegram.connectionProxyIsApplied(proxy)
            }
            guard revision == refreshRevision else { return }
            guard applied else {
                status = localizedUI("Waiting for Telegram connection")
                return
            }
            status = webProxy.map { "WEB · \($0.server)" }
                ?? proxy.map { "SOCKS5 · \($0.server):\($0.port)" }
                ?? localizedUI("Direct / System VPN")
            errorMessage = nil
        } catch {
            guard revision == refreshRevision else { return }
            status = localizedUI("Proxy could not be applied")
            errorMessage = UserFacingError.message(for: error)
        }
    }
}

#if os(iOS)
extension TelegramProxyController: CLLocationManagerDelegate {
    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor [weak self] in self?.completeWiFiAuthorization() }
    }
}
#endif

@MainActor
private final class TelegramProxyTCPProbe {
    private let connection: NWConnection
    private let handshake: SOCKS5ProxyConfiguration?
    private var continuation: CheckedContinuation<Void, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var localNetworkDenied = false
    private var waitingError: NWError?

    private enum ProbeError: LocalizedError {
        case localNetworkDenied, timeout, invalidConfiguration
        case network(String)
        var errorDescription: String? {
            switch self {
            case .invalidConfiguration:
                localizedUI("Invalid SOCKS5 proxy settings.")
            case let .network(message):
                String(format: localizedUI("Network error: %@"), message)
            case .localNetworkDenied:
                localizedUI("iOS denied local network access. Allow Telisten in Settings → Privacy & Security → Local Network.")
            case .timeout:
                localizedUI("The proxy TCP connection timed out. Check Wi-Fi routing, client isolation, and the proxy firewall.")
            }
        }
    }

    init(proxy: SOCKS5ProxyConfiguration, localInterface: NWInterface.InterfaceType? = nil) throws {
        guard proxy.isValid, let value = UInt16(proxy.normalized.port),
              let port = NWEndpoint.Port(rawValue: value) else { throw ProbeError.invalidConfiguration }
        let parameters = NWParameters.tcp
        if let localInterface { parameters.requiredInterfaceType = localInterface }
        handshake = localInterface == nil ? nil : proxy
        connection = NWConnection(host: NWEndpoint.Host(proxy.normalized.server), port: port, using: parameters)
    }

    func cancel() {
        finish(.failure(CancellationError()))
    }

    func run() async throws {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            connection.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in self?.receive(state) }
            }
            connection.start(queue: DispatchQueue(label: "Telisten.proxy-tcp-test"))
            // Manual tests allow time for the permission prompt. Automatic
            // checks retry on the next poll if the prompt is still open.
            timeoutTask = Task { [self] in
                do { try await Task.sleep(for: .seconds(handshake == nil ? 15 : 1)) }
                catch { return }
                if self.localNetworkDenied {
                    self.finish(.failure(ProbeError.localNetworkDenied))
                } else if let error = self.waitingError {
                    self.finish(.failure(ProbeError.network(String(describing: error))))
                } else {
                    self.finish(.failure(ProbeError.timeout))
                }
            }
        }
    }

    private func receive(_ state: NWConnection.State) {
        if connection.currentPath?.unsatisfiedReason == .localNetworkDenied {
            localNetworkDenied = true
        }
        switch state {
        case .ready:
            guard let handshake else {
                finish(.success(()))
                return
            }
            checkSOCKS5(handshake)
        case let .waiting(error):
            waitingError = error
            // Network.framework can keep refused TCP connections in waiting
            // rather than failed. Report this concrete error without hiding it
            // behind the general test deadline.
            if !localNetworkDenied, case .posix(.ECONNREFUSED) = error {
                finish(.failure(ProbeError.network(String(describing: error))))
            }
        case let .failed(error):
            if localNetworkDenied { finish(.failure(ProbeError.localNetworkDenied)) }
            else { finish(.failure(ProbeError.network(String(describing: error)))) }
        default: break
        }
    }

    private func checkSOCKS5(_ proxy: SOCKS5ProxyConfiguration) {
        let method: UInt8 = proxy.username.isEmpty && proxy.password.isEmpty ? 0 : 2
        exchange(Data([5, 1, method]), expecting: Data([5, method])) { [weak self] in
            guard let self else { return }
            guard method == 2 else {
                self.finish(.success(()))
                return
            }
            // Send credentials only after the server selects username/password auth.
            var request = Data([1, UInt8(proxy.username.utf8.count)])
            request.append(contentsOf: proxy.username.utf8)
            request.append(UInt8(proxy.password.utf8.count))
            request.append(contentsOf: proxy.password.utf8)
            self.exchange(request, expecting: Data([1, 0])) { [weak self] in
                self?.finish(.success(()))
            }
        }
    }

    private func exchange(_ request: Data, expecting reply: Data, success: @escaping @MainActor @Sendable () -> Void) {
        connection.send(content: request, completion: .contentProcessed { [weak self] error in
            Task { @MainActor in
                guard let self, self.continuation != nil else { return }
                if let error {
                    self.finish(.failure(error))
                    return
                }
                self.connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { [weak self] data, _, _, error in
                    Task { @MainActor in
                        guard let self, self.continuation != nil else { return }
                        guard error == nil, data == reply else {
                            self.finish(.failure(ProbeError.invalidConfiguration))
                            return
                        }
                        success()
                    }
                }
            }
        })
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeoutTask?.cancel()
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(with: result)
    }
}
