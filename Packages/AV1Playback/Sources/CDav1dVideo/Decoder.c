#include "Decoder.h"
#include <Libdav1d/dav1d/dav1d.h>
#include <stdlib.h>
#include <string.h>

struct TelistenDecoder {
    Dav1dContext *context;
    CVPixelBufferPoolRef pool;
    int width, height;
    OSType format;
};

TelistenDecoder *decoderCreate(void) {
    TelistenDecoder *decoder = calloc(1, sizeof(*decoder));
    if (!decoder) return NULL;
    Dav1dSettings settings;
    dav1d_default_settings(&settings);
    settings.n_threads = 4;
    settings.max_frame_delay = 1;
    settings.frame_size_limit = 4096 * 2304;
    if (dav1d_open(&decoder->context, &settings) < 0) {
        free(decoder);
        return NULL;
    }
    return decoder;
}

void decoderDestroy(TelistenDecoder *decoder) {
    dav1d_close(&decoder->context);
    if (decoder->pool) CVPixelBufferPoolRelease(decoder->pool);
    free(decoder);
}

// The caller drains all available frames before submitting the next packet.
OSStatus decoderSubmit(TelistenDecoder *decoder, CMSampleBufferRef packet) {
    CMBlockBufferRef block = CMSampleBufferGetDataBuffer(packet);
    if (!block) return -EINVAL;
    size_t length = CMBlockBufferGetDataLength(block);
    if (!length || length > 64 * 1024 * 1024) return -EINVAL;
    Dav1dData input = {0};
    uint8_t *dst = dav1d_data_create(&input, length);
    if (!dst) return -ENOMEM;
    OSStatus status = CMBlockBufferCopyDataBytes(block, 0, length, dst);
    input.m.timestamp = CMTimeConvertScale(CMSampleBufferGetPresentationTimeStamp(packet), 1000000,
                                          kCMTimeRoundingMethod_Default).value;
    if (!status) status = dav1d_send_data(decoder->context, &input);
    if (status) dav1d_data_unref(&input);
    return status;
}

static OSStatus preparePool(TelistenDecoder *decoder, int width, int height, OSType format) {
    if (decoder->pool && decoder->width == width && decoder->height == height && decoder->format == format) return 0;
    if (decoder->pool) CVPixelBufferPoolRelease(decoder->pool);
    decoder->pool = NULL;
    decoder->width = width;
    decoder->height = height;
    decoder->format = format;
    const void *keys[] = {kCVPixelBufferWidthKey, kCVPixelBufferHeightKey, kCVPixelBufferPixelFormatTypeKey,
                          kCVPixelBufferIOSurfacePropertiesKey};
    const void *values[] = {CFNumberCreate(NULL, kCFNumberIntType, &width),
                            CFNumberCreate(NULL, kCFNumberIntType, &height),
                            CFNumberCreate(NULL, kCFNumberSInt32Type, &format),
                            CFDictionaryCreate(NULL, NULL, NULL, 0, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks)};
    CFDictionaryRef attributes = CFDictionaryCreate(NULL, keys, values, 4,
                                                   &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    OSStatus status = CVPixelBufferPoolCreate(NULL, NULL, attributes, &decoder->pool);
    CFRelease(attributes);
    for (int i = 0; i < 4; ++i) CFRelease(values[i]);
    return status;
}

// Convert planar dav1d output into CoreVideo NV12 or P010, respecting row padding.
static void copyPlanes(const Dav1dPicture *picture, CVPixelBufferRef pixel) {
    for (int plane = 0; plane < 2; ++plane) {
        int width = plane ? (picture->p.w + 1) / 2 : picture->p.w;
        int height = plane ? (picture->p.h + 1) / 2 : picture->p.h;
        uint8_t *dst = CVPixelBufferGetBaseAddressOfPlane(pixel, plane);
        for (int row = 0; row < height; ++row) {
            ptrdiff_t offset = row * picture->stride[plane];
            const uint8_t *a = (uint8_t *)picture->data[plane] + offset;
            const uint8_t *b = plane ? (uint8_t *)picture->data[2] + offset : NULL;
            if (picture->p.bpc == 8) {
                if (!plane) memcpy(dst, a, width);
                else for (int x = 0; x < width; ++x) {
                    dst[2*x] = a[x];
                    dst[2*x+1] = b[x];
                }
            } else {
                uint16_t *out = (uint16_t *)dst;
                for (int x = 0; x < width; ++x) {
                    *out++ = ((const uint16_t *)a)[x] << 6;
                    if (plane) *out++ = ((const uint16_t *)b)[x] << 6;
                }
            }
            dst += CVPixelBufferGetBytesPerRowOfPlane(pixel, plane);
        }
    }
}

// A successful call with no frame means the decoder needs more compressed data.
static OSStatus decoderReceive(TelistenDecoder *decoder, CMSampleBufferRef *frame) {
    *frame = NULL;
    Dav1dPicture picture = {0};
    OSStatus status = dav1d_get_picture(decoder->context, &picture);
    if (status == DAV1D_ERR(EAGAIN)) return 0;
    if (status) return status;
    CVPixelBufferRef pixel = NULL;
    CMVideoFormatDescriptionRef description = NULL;
    if (picture.p.layout != DAV1D_PIXEL_LAYOUT_I420 || (picture.p.bpc != 8 && picture.p.bpc != 10)) {
        status = -ENOTSUP;
        goto done;
    }
    bool full = picture.seq_hdr->color_range;
    OSType format = picture.p.bpc == 8
        ? (full ? kCVPixelFormatType_420YpCbCr8BiPlanarFullRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        : (full ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
    status = preparePool(decoder, picture.p.w, picture.p.h, format);
    if (status) goto done;
    status = CVPixelBufferPoolCreatePixelBuffer(NULL, decoder->pool, &pixel);
    if (status) goto done;
    status = CVPixelBufferLockBaseAddress(pixel, 0);
    if (status) goto done;
    copyPlanes(&picture, pixel);
    CVPixelBufferUnlockBaseAddress(pixel, 0);
    // Preserve the source matrix when CoreVideo converts YUV for display.
    CFStringRef matrix = NULL;
    switch (picture.seq_hdr->mtrx) {
        case DAV1D_MC_BT709: matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2; break;
        case DAV1D_MC_BT601:
        case DAV1D_MC_BT470BG: matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4; break;
        case DAV1D_MC_BT2020_NCL: matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020; break;
        default: break;
    }
    if (matrix) CVBufferSetAttachment(pixel, kCVImageBufferYCbCrMatrixKey, matrix, kCVAttachmentMode_ShouldPropagate);
    status = CMVideoFormatDescriptionCreateForImageBuffer(NULL, pixel, &description);
    if (status) goto done;
    CMSampleTimingInfo timing = {kCMTimeInvalid, CMTimeMake(picture.m.timestamp, 1000000), kCMTimeInvalid};
    status = CMSampleBufferCreateReadyWithImageBuffer(NULL, pixel, description, &timing, frame);
done:
    if (description) CFRelease(description);
    if (pixel) CVPixelBufferRelease(pixel);
    dav1d_picture_unref(&picture);
    return status;
}

CMSampleBufferRef decoderCopyFrame(TelistenDecoder *decoder, OSStatus *status) {
    CMSampleBufferRef frame = NULL;
    *status = decoderReceive(decoder, &frame);
    return frame;
}
