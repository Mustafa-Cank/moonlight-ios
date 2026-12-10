//
//  FSRUpscaler.h
//  Moonlight
//
//  Client-side AMD FidelityFX Super Resolution 1.0 (EASU + RCAS) upscaler.
//  Decodes the stream with VideoToolbox and draws it into a CAMetalLayer
//  at the screen's native resolution instead of letting
//  AVSampleBufferDisplayLayer do a plain bilinear stretch.
//
//  FSR 1.0 is Copyright (c) 2021 Advanced Micro Devices, Inc. (MIT License).
//

@import AVFoundation;
@import QuartzCore;

NS_ASSUME_NONNULL_BEGIN

@interface FSRUpscaler : NSObject

// NO if the user turned FSR off in the Settings app.
+ (BOOL)isEnabled;

// The layer that shows the upscaled picture. Add it to the view hierarchy.
@property (nonatomic, readonly) CAMetalLayer* layer;

// Returns nil if Metal is unavailable.
- (nullable instancetype)init;

// Called on the main thread when the layer's bounds are set.
- (void)updateDrawableSizeForBounds:(CGRect)bounds scale:(CGFloat)scale;

// Prepares a decoder for this format. Returns NO if FSR should not be used
// for this stream (decoder unavailable, or the stream is already at least as
// large as the screen), in which case the caller should use its normal path.
- (BOOL)prepareForFormatDescription:(CMVideoFormatDescriptionRef)formatDesc;

// Decodes one frame and keeps it as the newest frame. Returns noErr on
// success. On failure the caller should request an IDR frame.
- (OSStatus)decodeAndRenderSampleBuffer:(CMSampleBufferRef)sampleBuffer;

// Draws the newest decoded frame, if there is one. Main thread, once per refresh.
- (void)renderLatestFrame;

// One line for the performance overlay.
- (NSString*)statsText;

// Tears down the decoder (e.g. when the stream stops or the app is backgrounded).
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
