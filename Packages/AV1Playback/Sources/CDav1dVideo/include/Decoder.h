#pragma once
#include <CoreMedia/CoreMedia.h>

typedef struct TelistenDecoder TelistenDecoder;
TelistenDecoder * _Nullable decoderCreate(void);
void decoderDestroy(TelistenDecoder * _Nonnull decoder);
OSStatus decoderSubmit(TelistenDecoder * _Nonnull decoder, CMSampleBufferRef _Nonnull packet);
CMSampleBufferRef _Nullable decoderCopyFrame(TelistenDecoder * _Nonnull decoder, OSStatus * _Nonnull status) CF_RETURNS_RETAINED;
