#import "AppleLinkMoonlightBridge.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Limelight.h>
#import <arpa/inet.h>
#import <opus/opus.h>
#import <stdatomic.h>
#import <string.h>

static const int kAudioBufferCount = 6;
static const int kMaxPcmSamplesPerChannel = 960; // 20ms @ 48kHz

typedef struct {
    OpusDecoder *decoder;
    AudioQueueRef queue;
    AudioQueueBufferRef buffers[kAudioBufferCount];
    int nextBufferIndex;
    int channelCount;
    int samplesPerFrame;
    BOOL enabled;
    BOOL started;
    int16_t pcmScratch[kMaxPcmSamplesPerChannel * 2];
} ALMoonlightAudioState;

static __weak AppleLinkMoonlightBridge *gActiveBridge = nil;
static ALMoonlightAudioState gAudio = {0};
static atomic_bool gConnected = false;

static void alAudioQueueCallback(void *inUserData, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    (void)inUserData;
    (void)inAQ;
    (void)inBuffer;
}

// ---- Video Decoder Callbacks ----

static int alDrSetup(int videoFormat, int width, int height, int redrawRate, void *context, int drFlags) {
    (void)context;
    (void)drFlags;
    AppleLinkMoonlightBridge *bridge = gActiveBridge;
    if (bridge) {
        [bridge.delegate moonlightDidSetupVideoWithFormat:videoFormat width:width height:height fps:redrawRate];
    }
    return 0;
}

static void alDrStart(void) {}
static void alDrStop(void) {}
static void alDrCleanup(void) {}

static int alDrSubmitDecodeUnit(PDECODE_UNIT decodeUnit) {
    AppleLinkMoonlightBridge *bridge = gActiveBridge;
    if (!bridge || !decodeUnit || decodeUnit->fullLength <= 0) {
        return DR_OK;
    }

    NSMutableData *au = [NSMutableData dataWithCapacity:(NSUInteger)decodeUnit->fullLength];
    PLENTRY entry = decodeUnit->bufferList;
    while (entry != NULL) {
        if (entry->data != NULL && entry->length > 0) {
            [au appendBytes:entry->data length:(NSUInteger)entry->length];
        }
        entry = entry->next;
    }

    if (au.length > 0) {
        BOOL isKey = (decodeUnit->frameType == FRAME_TYPE_IDR);
        [bridge.delegate moonlightDidReceiveAccessUnit:au isKeyFrame:isKey ptsMs:(int64_t)decodeUnit->presentationTimeMs];
    }
    return DR_OK;
}

// ---- Audio Renderer Callbacks (Opus -> AudioQueue) ----

static int alArInit(int audioConfiguration, const POPUS_MULTISTREAM_CONFIGURATION opusConfig, void *context, int arFlags) {
    (void)audioConfiguration;
    (void)context;
    (void)arFlags;

    if (!gAudio.enabled || !opusConfig) {
        return 0;
    }

    int err = OPUS_OK;
    int channels = opusConfig->channelCount > 0 ? opusConfig->channelCount : 2;
    if (channels > 2) channels = 2;
    int sampleRate = opusConfig->sampleRate > 0 ? opusConfig->sampleRate : 48000;
    int samplesPerFrame = opusConfig->samplesPerFrame > 0 ? opusConfig->samplesPerFrame : 240;

    gAudio.channelCount = channels;
    gAudio.samplesPerFrame = samplesPerFrame;
    gAudio.nextBufferIndex = 0;
    gAudio.started = NO;

    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *sessionErr = nil;
    [session setCategory:AVAudioSessionCategoryPlayback
             withOptions:AVAudioSessionCategoryOptionMixWithOthers
                   error:&sessionErr];
    [session setPreferredSampleRate:sampleRate error:nil];
    [session setPreferredIOBufferDuration:0.005 error:nil];
    [session setActive:YES error:nil];

    gAudio.decoder = opus_decoder_create(sampleRate, channels, &err);
    if (err != OPUS_OK || gAudio.decoder == NULL) {
        gAudio.decoder = NULL;
        return 0;
    }

    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = sampleRate;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    asbd.mBitsPerChannel = 16;
    asbd.mChannelsPerFrame = (UInt32)channels;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = (UInt32)(channels * sizeof(int16_t));
    asbd.mBytesPerPacket = asbd.mBytesPerFrame;

    OSStatus st = AudioQueueNewOutput(&asbd, alAudioQueueCallback, NULL, NULL, NULL, 0, &gAudio.queue);
    if (st != noErr || gAudio.queue == NULL) {
        opus_decoder_destroy(gAudio.decoder);
        gAudio.decoder = NULL;
        gAudio.queue = NULL;
        return 0;
    }

    UInt32 bufBytes = (UInt32)(kMaxPcmSamplesPerChannel * channels * sizeof(int16_t));
    for (int i = 0; i < kAudioBufferCount; i++) {
        AudioQueueAllocateBuffer(gAudio.queue, bufBytes, &gAudio.buffers[i]);
    }
    AudioQueueStart(gAudio.queue, NULL);
    gAudio.started = YES;
    return 0;
}

static void alArStart(void) {}
static void alArStop(void) {}

static void alArCleanup(void) {
    if (gAudio.queue != NULL) {
        AudioQueueStop(gAudio.queue, true);
        for (int i = 0; i < kAudioBufferCount; i++) {
            if (gAudio.buffers[i] != NULL) {
                AudioQueueFreeBuffer(gAudio.queue, gAudio.buffers[i]);
                gAudio.buffers[i] = NULL;
            }
        }
        AudioQueueDispose(gAudio.queue, true);
        gAudio.queue = NULL;
    }
    if (gAudio.decoder != NULL) {
        opus_decoder_destroy(gAudio.decoder);
        gAudio.decoder = NULL;
    }
    gAudio.started = NO;
}

static void alArDecodeAndPlaySample(char *sampleData, int sampleLength) {
    if (!gAudio.enabled || !gAudio.started || gAudio.decoder == NULL || gAudio.queue == NULL) {
        return;
    }
    if (sampleData == NULL || sampleLength <= 0) {
        return;
    }

    int decoded = opus_decode(gAudio.decoder,
                              (const unsigned char *)sampleData,
                              sampleLength,
                              gAudio.pcmScratch,
                              kMaxPcmSamplesPerChannel,
                              0);
    if (decoded <= 0) {
        return;
    }

    AudioQueueBufferRef buf = gAudio.buffers[gAudio.nextBufferIndex];
    gAudio.nextBufferIndex = (gAudio.nextBufferIndex + 1) % kAudioBufferCount;
    if (buf == NULL) return;

    UInt32 byteLen = (UInt32)(decoded * gAudio.channelCount * sizeof(int16_t));
    if (byteLen > buf->mAudioDataBytesCapacity) {
        byteLen = buf->mAudioDataBytesCapacity;
    }
    memcpy(buf->mAudioData, gAudio.pcmScratch, byteLen);
    buf->mAudioDataByteSize = byteLen;
    AudioQueueEnqueueBuffer(gAudio.queue, buf, 0, NULL);
}

// ---- Connection Listener Callbacks ----

static void alClStageStarting(int stage) {
    AppleLinkMoonlightBridge *bridge = gActiveBridge;
    const char *name = LiGetStageName(stage);
    if (bridge && name) {
        NSString *s = [NSString stringWithUTF8String:name];
        dispatch_async(dispatch_get_main_queue(), ^{
            [bridge.delegate moonlightDidChangeStage:s];
        });
    }
}

static void alClStageComplete(int stage) { (void)stage; }

static void alClStageFailed(int stage, int errorCode) {
    AppleLinkMoonlightBridge *bridge = gActiveBridge;
    const char *name = LiGetStageName(stage);
    NSString *msg = [NSString stringWithFormat:@"阶段 %s 失败 (错误码 %d)", name ? name : "unknown", errorCode];
    if (bridge) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [bridge.delegate moonlightDidTerminateWithErrorCode:errorCode message:msg];
        });
    }
}

static void alClConnectionStarted(void) {
    atomic_store(&gConnected, true);
    AppleLinkMoonlightBridge *bridge = gActiveBridge;
    if (bridge) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [bridge.delegate moonlightDidStartConnection];
        });
    }
}

static void alClConnectionTerminated(int errorCode) {
    atomic_store(&gConnected, false);
    AppleLinkMoonlightBridge *bridge = gActiveBridge;
    NSString *msg = (errorCode == 0)
        ? @"串流已断开"
        : [NSString stringWithFormat:@"连接中断 (错误码 %d)", errorCode];
    if (bridge) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [bridge.delegate moonlightDidTerminateWithErrorCode:errorCode message:msg];
        });
    }
}

static void alClLogMessage(const char *format, ...) {
    (void)format;
}

static void alClRumble(unsigned short controllerNumber, unsigned short lowFreqMotor, unsigned short highFreqMotor) {
    (void)controllerNumber; (void)lowFreqMotor; (void)highFreqMotor;
}

static void alClConnectionStatusUpdate(int connectionStatus) {
    (void)connectionStatus;
}

static void alClSetHdrMode(bool enabled) {
    (void)enabled;
}

@interface AppleLinkMoonlightBridge ()
@property (nonatomic, strong) dispatch_queue_t connQueue;
@property (nonatomic, assign) BOOL stopping;
@end

@implementation AppleLinkMoonlightBridge

- (instancetype)init {
    self = [super init];
    if (self) {
        _connQueue = dispatch_queue_create("com.applelink.moonlight.conn", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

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
             enableAudio:(BOOL)enableAudio {
    self.stopping = NO;
    gActiveBridge = self;
    gAudio.enabled = enableAudio;
    atomic_store(&gConnected, false);

    NSString *addrCopy = [address copy];
    NSString *appVerCopy = [appVersion copy];
    NSString *gfeVerCopy = [gfeVersion copy];
    NSString *rtspCopy = [rtspUrl copy];
    NSData *riKeyCopy = [riKey copy];

    dispatch_async(self.connQueue, ^{
        SERVER_INFORMATION serverInfo;
        LiInitializeServerInformation(&serverInfo);
        serverInfo.address = addrCopy.UTF8String;
        serverInfo.serverInfoAppVersion = appVerCopy.UTF8String;
        serverInfo.serverInfoGfeVersion = gfeVerCopy.UTF8String;
        serverInfo.rtspSessionUrl = rtspCopy.length > 0 ? rtspCopy.UTF8String : NULL;
        serverInfo.serverCodecModeSupport = codecSupport;

        STREAM_CONFIGURATION streamConfig;
        LiInitializeStreamConfiguration(&streamConfig);
        streamConfig.width = width;
        streamConfig.height = height;
        streamConfig.fps = fps;
        streamConfig.bitrate = bitrateKbps;
        streamConfig.packetSize = 1024;
        streamConfig.streamingRemotely = STREAM_CFG_AUTO;
        streamConfig.audioConfiguration = AUDIO_CONFIGURATION_STEREO;
        streamConfig.supportedVideoFormats = enableHevc
            ? (VIDEO_FORMAT_H265 | VIDEO_FORMAT_H264)
            : VIDEO_FORMAT_H264;
        streamConfig.colorSpace = COLORSPACE_REC_709;
        streamConfig.colorRange = COLOR_RANGE_LIMITED;
        streamConfig.encryptionFlags = ENCFLG_AUDIO;

        if (riKeyCopy.length >= 16) {
            memcpy(streamConfig.remoteInputAesKey, riKeyCopy.bytes, 16);
        }
        uint32_t beId = htonl(riKeyId);
        memcpy(streamConfig.remoteInputAesIv, &beId, 4);

        DECODER_RENDERER_CALLBACKS drCallbacks;
        LiInitializeVideoCallbacks(&drCallbacks);
        drCallbacks.setup = alDrSetup;
        drCallbacks.start = alDrStart;
        drCallbacks.stop = alDrStop;
        drCallbacks.cleanup = alDrCleanup;
        drCallbacks.submitDecodeUnit = alDrSubmitDecodeUnit;
        drCallbacks.capabilities = CAPABILITY_DIRECT_SUBMIT;

        AUDIO_RENDERER_CALLBACKS arCallbacks;
        LiInitializeAudioCallbacks(&arCallbacks);
        arCallbacks.init = alArInit;
        arCallbacks.start = alArStart;
        arCallbacks.stop = alArStop;
        arCallbacks.cleanup = alArCleanup;
        arCallbacks.decodeAndPlaySample = alArDecodeAndPlaySample;
        arCallbacks.capabilities = CAPABILITY_DIRECT_SUBMIT;

        CONNECTION_LISTENER_CALLBACKS clCallbacks;
        LiInitializeConnectionCallbacks(&clCallbacks);
        clCallbacks.stageStarting = alClStageStarting;
        clCallbacks.stageComplete = alClStageComplete;
        clCallbacks.stageFailed = alClStageFailed;
        clCallbacks.connectionStarted = alClConnectionStarted;
        clCallbacks.connectionTerminated = alClConnectionTerminated;
        clCallbacks.logMessage = alClLogMessage;
        clCallbacks.rumble = alClRumble;
        clCallbacks.connectionStatusUpdate = alClConnectionStatusUpdate;
        clCallbacks.setHdrMode = alClSetHdrMode;

        int rc = LiStartConnection(&serverInfo, &streamConfig, &clCallbacks, &drCallbacks, &arCallbacks, NULL, 0, NULL, 0);
        if (rc != 0 && !self.stopping) {
            atomic_store(&gConnected, false);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.delegate moonlightDidTerminateWithErrorCode:rc
                                                          message:[NSString stringWithFormat:@"串流启动失败 (错误码 %d)", rc]];
            });
        }
    });
}

- (void)stop {
    if (self.stopping) return;
    self.stopping = YES;
    atomic_store(&gConnected, false);
    LiInterruptConnection();
    dispatch_async(self.connQueue, ^{
        LiStopConnection();
        if (gActiveBridge == self) {
            gActiveBridge = nil;
        }
    });
}

- (void)sendTouchEvent:(uint8_t)eventType
             pointerId:(uint32_t)pointerId
                     x:(float)x
                     y:(float)y
              pressure:(float)pressure {
    if (!atomic_load(&gConnected)) return;
    LiSendTouchEvent(eventType, pointerId, x, y, pressure, 0.0f, 0.0f, LI_ROT_UNKNOWN);
}

- (void)sendMousePositionX:(int16_t)x y:(int16_t)y refWidth:(int16_t)refWidth refHeight:(int16_t)refHeight {
    if (!atomic_load(&gConnected)) return;
    LiSendMousePositionEvent(x, y, refWidth, refHeight);
}

- (void)sendMouseButtonDown:(BOOL)down button:(int)button {
    if (!atomic_load(&gConnected)) return;
    LiSendMouseButtonEvent(down ? BUTTON_ACTION_PRESS : BUTTON_ACTION_RELEASE, button);
}

- (void)sendKeyCode:(int16_t)windowsVk down:(BOOL)down modifiers:(uint8_t)modifiers {
    if (!atomic_load(&gConnected)) return;
    LiSendKeyboardEvent(windowsVk, down ? KEY_ACTION_DOWN : KEY_ACTION_UP, (char)modifiers);
}

- (void)sendUtf8Text:(NSString *)text {
    if (!atomic_load(&gConnected) || text.length == 0) return;
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (utf8.length > 0) {
        LiSendUtf8TextEvent((const char *)utf8.bytes, (unsigned int)utf8.length);
    }
}

- (int)estimatedRttMs {
    if (!atomic_load(&gConnected)) return 0;
    uint32_t rtt = 0, variance = 0;
    if (LiGetEstimatedRttInfo(&rtt, &variance)) {
        return (int)rtt;
    }
    return 0;
}

@end
