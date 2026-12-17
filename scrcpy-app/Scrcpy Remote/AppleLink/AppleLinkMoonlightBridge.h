#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@protocol AppleLinkMoonlightBridgeDelegate <NSObject>
- (void)moonlightDidSetupVideoWithFormat:(int)videoFormat width:(int)width height:(int)height fps:(int)fps;
- (void)moonlightDidReceiveAccessUnit:(NSData *)annexBData isKeyFrame:(BOOL)isKeyFrame ptsMs:(int64_t)ptsMs;
- (void)moonlightDidChangeStage:(NSString *)stageName;
- (void)moonlightDidStartConnection;
- (void)moonlightDidTerminateWithErrorCode:(int)errorCode message:(NSString *)message;
@end

@interface AppleLinkMoonlightBridge : NSObject

@property (nonatomic, weak, nullable) id<AppleLinkMoonlightBridgeDelegate> delegate;

- (void)startWithAddress:(NSString *)address
              appVersion:(NSString *)appVersion
              gfeVersion:(NSString *)gfeVersion
          rtspSessionUrl:(NSString *)rtspUrl
  serverCodecModeSupport:(int)codecSupport
                   width:(int)width
                  height:(int)height
                     fps:(int)fps
             bitrateKbps:(int)bitrateKbps
                   riKey:(NSData *)riKey
                 riKeyId:(uint32_t)riKeyId
              enableHevc:(BOOL)enableHevc
             enableAudio:(BOOL)enableAudio;

- (void)stop;

- (void)sendTouchEvent:(uint8_t)eventType
             pointerId:(uint32_t)pointerId
                     x:(float)x
                     y:(float)y
              pressure:(float)pressure;

- (void)sendMousePositionX:(int16_t)x y:(int16_t)y refWidth:(int16_t)refWidth refHeight:(int16_t)refHeight;
- (void)sendMouseButtonDown:(BOOL)down button:(int)button;
- (void)sendKeyCode:(int16_t)windowsVk down:(BOOL)down modifiers:(uint8_t)modifiers;
- (void)sendUtf8Text:(NSString *)text;
- (int)estimatedRttMs;

@end

NS_ASSUME_NONNULL_END
