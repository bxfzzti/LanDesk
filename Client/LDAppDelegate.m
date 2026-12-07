#import "LDAppDelegate.h"
#import "LDLogger.h"
#import "LDNetworkClient.h"
#import "LDVideoView.h"
#import "LDAudioPlayer.h"
#import "LDShortcutGrabber.h"
#import "LDClipboardSync.h"

@interface LDAppDelegate () <NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate>

@property (nonatomic, strong) LDNetworkClient *network;
@property (nonatomic, strong) LDAudioPlayer *audioPlayer;
@property (nonatomic, strong) LDShortcutGrabber *grabber;
@property (nonatomic, strong) LDClipboardSync *clipboardSync;

// Launcher UI
@property (nonatomic, strong) NSWindow *launcherWindow;
@property (nonatomic, strong) NSTableView *hostsTable;
@property (nonatomic, strong) NSArray<LDDiscoveredHost *> *discoveredHosts;
@property (nonatomic, strong) NSTextField *ipField;
@property (nonatomic, strong) NSTextField *portField;
@property (nonatomic, strong) NSTextField *pinField;
@property (nonatomic, strong) NSPopUpButton *bitratePopup;
@property (nonatomic, strong) NSSegmentedControl *fpsControl;
@property (nonatomic, strong) NSButton *audioCheck;
@property (nonatomic, strong) NSButton *autoFullCheck;
@property (nonatomic, strong) NSButton *trustDeviceCheck;
@property (nonatomic, strong) NSButton *connectBtn;
@property (nonatomic, strong) NSTextField *launcherStatus;

// Session UI
@property (nonatomic, strong) NSWindow *sessionWindow;
@property (nonatomic, strong) LDVideoView *videoView;
@property (nonatomic, strong) NSVisualEffectView *hudBar;
@property (nonatomic, strong) NSTextField *hudTelemetry;
@property (nonatomic, strong) NSButton *hudGrabBtn;
@property (nonatomic, strong) NSButton *hudAudioBtn;
@property (nonatomic, strong) NSPopUpButton *hudBitratePopup;
@property (nonatomic, strong) NSButton *hudFpsBtn;
@property (nonatomic, strong) NSPopUpButton *hudResPopup;
@property (nonatomic, strong) NSPopUpButton *hudDisplayPopup;
@property (nonatomic, strong) NSButton *hudCoolBtn;
@property (nonatomic, strong) NSButton *hudVirtualDisplayBtn;
@property (nonatomic, strong) NSButton *hudFillBtn;
@property (nonatomic, strong) NSButton *hudFullscreenBtn;
@property (nonatomic, strong) NSButton *hudClipboardBtn;
@property (nonatomic, strong) NSButton *hudCursorBtn;
@property (nonatomic, strong) NSTextField *toastLabel;
@property (nonatomic, strong) NSTimer *hudHideTimer;
@property (nonatomic, strong) NSTimer *toastHideTimer;

// Telemetry state
@property (nonatomic, copy) NSString *remoteHostName;
@property (nonatomic, copy) NSArray<NSDictionary *> *remoteDisplays;
@property (nonatomic, assign) uint32_t activeDisplayId;
@property (nonatomic, assign) double currentRttMs;
@property (nonatomic, assign) int currentFps;
@property (nonatomic, assign) double currentMbps;
@property (nonatomic, assign) BOOL sessionAudioMuted;
@property (nonatomic, assign) BOOL sessionVirtualDisplay;
@property (nonatomic, assign) BOOL sessionClipboardOn;
@property (nonatomic, assign) BOOL sessionRemoteCursor;
@property (nonatomic, assign) BOOL sessionFillScreen;
@property (nonatomic, assign) BOOL sessionCoolMode;
@property (nonatomic, assign) int sessionFps;
@property (nonatomic, assign) BOOL remoteScreenLocked;
@property (nonatomic, assign) BOOL remoteSecureInput;
@property (nonatomic, assign) BOOL autoCoolAppliedForSW;
@property (nonatomic, strong, nullable) NSData *pendingVideoConfig;
@property (nonatomic, assign) int heartbeatTicks;

// Auto-reconnect state
@property (nonatomic, strong, nullable) nw_endpoint_t lastEndpoint;
@property (nonatomic, copy, nullable) NSString *lastManualHost;
@property (nonatomic, assign) uint16_t lastManualPort;
@property (nonatomic, copy) NSString *lastPin;
@property (nonatomic, assign) int lastBitrateMbps;
@property (nonatomic, assign) int lastFps;
@property (nonatomic, assign) BOOL lastAudioOn;
@property (nonatomic, assign) BOOL userInitiatedDisconnect;
@property (nonatomic, assign) int reconnectAttempts;
@property (nonatomic, assign) BOOL sessionWasEstablished;

@end

static NSString *const kPrefHostIP      = @"ld.client.lastHostIP";
static NSString *const kPrefPort        = @"ld.client.lastPort";
static NSString *const kPrefPin         = @"ld.client.lastPin";
static NSString *const kPrefBitrateIdx  = @"ld.client.bitrateIdx";
static NSString *const kPrefFpsIdx      = @"ld.client.fpsIdx";
static NSString *const kPrefAudioOn     = @"ld.client.audioOn";
static NSString *const kPrefAutoFull    = @"ld.client.autoFullScreen";
static NSString *const kPrefFillScreen  = @"ld.client.fillScreen";
static NSString *const kPrefTrustDevice = @"ld.client.trustDevice";
static NSString *const kPrefCoolMode    = @"ld.client.coolMode";

@implementation LDAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    [self setupAppMenu];

    self.discoveredHosts = @[];
    self.network = [[LDNetworkClient alloc] init];
    self.audioPlayer = [[LDAudioPlayer alloc] init];
    self.grabber = [[LDShortcutGrabber alloc] init];
    self.clipboardSync = [[LDClipboardSync alloc] init];
    self.sessionClipboardOn = YES;

    [self bindSubsystems];
    [self buildLauncherWindow];
    [self.launcherWindow makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];

    [self.network startBrowsing];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.grabber stop];
    [self.clipboardSync stop];
    [self.audioPlayer stop];
    [self.network stopBrowsing];
    [self.network disconnect];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

- (void)setupAppMenu {
    NSMenu *menubar = [[NSMenu alloc] init];
    NSMenuItem *appMenuItem = [[NSMenuItem alloc] init];
    [menubar addItem:appMenuItem];
    NSMenu *appMenu = [[NSMenu alloc] init];
    [appMenu addItemWithTitle:@"退出 LanDesk" action:@selector(terminate:) keyEquivalent:@"q"];
    [appMenuItem setSubmenu:appMenu];

    // Add standard Edit menu so Cmd+V works smoothly in PIN / IP inputs
    NSMenuItem *editItem = [[NSMenuItem alloc] initWithTitle:@"编辑" action:nil keyEquivalent:@""];
    [menubar addItem:editItem];
    NSMenu *editMenu = [[NSMenu alloc] initWithTitle:@"编辑"];
    [editMenu addItemWithTitle:@"拷贝" action:@selector(copy:) keyEquivalent:@"c"];
    [editMenu addItemWithTitle:@"粘贴" action:@selector(paste:) keyEquivalent:@"v"];
    [editMenu addItemWithTitle:@"全选" action:@selector(selectAll:) keyEquivalent:@"a"];
    [editItem setSubmenu:editMenu];

    [NSApp setMainMenu:menubar];
}

#pragma mark - Subsystems Binding

- (void)bindSubsystems {
    __weak typeof(self) weakSelf = self;

    self.network.onHostsChanged = ^(NSArray<LDDiscoveredHost *> *hosts) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.discoveredHosts = hosts;
        [self.hostsTable reloadData];
        if (hosts.count > 0 && self.hostsTable.selectedRow < 0) {
            [self.hostsTable selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
        }
    };

    self.network.onWelcome = ^(NSDictionary *info) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        BOOL pendingApproval = [info[@"pendingApproval"] boolValue];
        NSString *err = info[@"error"];
        if (pendingApproval) {
            self.connectBtn.enabled = NO;
            self.launcherStatus.textColor = NSColor.systemBlueColor;
            self.launcherStatus.stringValue = @"正在等待被控端确认授权（请在对方屏幕点击允许）...";
            return;
        }
        BOOL ok = [info[@"ok"] boolValue];
        if (!ok) {
            self.userInitiatedDisconnect = YES;
            self.sessionWasEstablished = NO;
            self.reconnectAttempts = 0;
            self.connectBtn.enabled = YES;
            self.launcherStatus.stringValue = err ?: @"连接被拒绝";
            self.launcherStatus.textColor = NSColor.systemRedColor;
            return;
        }
        self.reconnectAttempts = 0;
        self.sessionWasEstablished = YES;
        self.userInitiatedDisconnect = NO;
        self.remoteHostName = info[@"hostName"] ?: @"远程 Mac";
        self.remoteDisplays = [info[@"displays"] isKindOfClass:NSArray.class] ? info[@"displays"] : @[];
        self.activeDisplayId = [info[@"activeDisplayId"] unsignedIntValue];
        CGFloat sw = MAX(640.0, [info[@"screenWidth"] doubleValue]);
        CGFloat sh = MAX(480.0, [info[@"screenHeight"] doubleValue]);
        self.sessionVirtualDisplay = [info[@"virtualDisplayActive"] boolValue];
        self.sessionRemoteCursor = info[@"showRemoteCursor"] ? [info[@"showRemoteCursor"] boolValue] : NO;
        self.sessionFps = ([info[@"fps"] intValue] == 30) ? 30 : 60;
        self.remoteScreenLocked = [info[@"screenLocked"] boolValue];
        self.remoteSecureInput = [info[@"secureInput"] boolValue];
        BOOL axGranted = info[@"accessibilityGranted"] ? [info[@"accessibilityGranted"] boolValue] : YES;

        BOOL alreadyInSession = (self.sessionWindow != nil && self.sessionWindow.isVisible);
        if (alreadyInSession) {
            self.videoView.remoteResolution = CGSizeMake(sw, sh);
            self.videoView.hideLocalCursor = self.sessionRemoteCursor;
            [self refreshHudButtons];
            [self updateTelemetryText];
            if (err.length > 0) {
                [self showToast:err duration:5.0];
            } else {
                [self showToast:[NSString stringWithFormat:@"画面已更新：%.0f×%.0f", sw, sh] duration:2.2];
            }
            return;
        }

        [self openSessionWindowWithResolution:CGSizeMake(sw, sh)];
        if (self.sessionCoolMode) {
            self.sessionFps = 30;
            [self.hudResPopup selectItemAtIndex:0];
            [self.hudBitratePopup selectItemAtIndex:0];
            if (sw > 1920.0) {
                [self.network sendControlJSON:@{@"cmd": @"setResolution", @"maxWidth": @1920}];
            }
            [self refreshHudButtons];
        }
        if (err.length > 0) {
            [self showToast:err duration:6.0];
        } else if (!axGranted) {
            [self showToast:@"被控端未授予「辅助功能」权限，当前无法键鼠输入！请在被控端 系统设置 → 隐私与安全性 → 辅助功能 勾选 LanDeskHost" duration:8.0];
        } else if (self.remoteScreenLocked) {
            [self showToast:@"🔒 被控端当前处于锁屏界面（若无法直接输密码，需先在本机/被控端解锁，或运行 LoginWindow 安装脚本）" duration:6.0];
        } else {
            [self showToast:[NSString stringWithFormat:@"已连接 %@（%d×%d · 🔒 TLS 加密 · 移至顶部可唤出工具栏）", self.remoteHostName, (int)sw, (int)sh] duration:3.5];
        }
    };

    self.network.onDisconnected = ^(NSString *reason) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (!self.userInitiatedDisconnect && self.sessionWasEstablished && self.reconnectAttempts < 3) {
            self.reconnectAttempts += 1;
            int attempt = self.reconnectAttempts;
            [self showToast:[NSString stringWithFormat:@"网络波动，正在自动重连 (%d/3)...", attempt] duration:2.5];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (self.userInitiatedDisconnect) return;
                [self updateClientBackingResolution];
                self.network.requestedMaxCaptureWidth = self.sessionCoolMode ? 1920 : 0;
                if (self.lastManualHost.length > 0) {
                    [self.network connectToHost:self.lastManualHost port:self.lastManualPort pin:self.lastPin bitrateMbps:self.lastBitrateMbps fps:self.lastFps audioEnabled:self.lastAudioOn];
                } else if (self.lastEndpoint != nil) {
                    [self.network connectToEndpoint:self.lastEndpoint pin:self.lastPin bitrateMbps:self.lastBitrateMbps fps:self.lastFps audioEnabled:self.lastAudioOn];
                } else {
                    [self teardownSessionAndShowLauncherWithMessage:reason ?: @"连接已断开"];
                }
            });
            return;
        }
        self.sessionWasEstablished = NO;
        self.reconnectAttempts = 0;
        [self teardownSessionAndShowLauncherWithMessage:reason ?: @"连接已断开"];
    };

    self.network.onVideoConfig = ^(NSData *cfg) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        LDVideoView *view = nil;
        @synchronized(self) {
            view = self.videoView;
            if (!view) {
                self.pendingVideoConfig = cfg;
            }
        }
        if (view) {
            [view applyVideoConfig:cfg];
        } else {
            LDLogInfo(@"Queued early VideoConfig before session window ready (%luB)", (unsigned long)cfg.length);
        }
    };

    self.network.onVideoFrame = ^(NSData *frame, BOOL isKey, uint32_t tsMs) {
        [weakSelf.videoView enqueueVideoFrame:frame isKeyframe:isKey tsMs:tsMs];
    };

    self.network.onAudioPCM = ^(NSData *pcm, uint32_t tsMs) {
        [weakSelf.audioPlayer enqueueInt16StereoPCM:pcm];
    };

    self.network.onClipboard = ^(uint8_t kind, NSData *content) {
        [weakSelf.clipboardSync applyRemoteKind:kind content:content];
    };

    self.network.onLatencyMs = ^(double rttMs) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.currentRttMs = rttMs;
        [self updateTelemetryText];
    };

    self.network.onControlJSON = ^(NSDictionary *obj) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSString *ev = obj[@"event"];
        if ([ev isEqualToString:@"sessionState"]) {
            BOOL wasLocked = self.remoteScreenLocked;
            BOOL nowLocked = [obj[@"screenLocked"] boolValue];
            BOOL nowSecure = [obj[@"secureInput"] boolValue];
            self.remoteScreenLocked = nowLocked;
            self.remoteSecureInput = nowSecure;
            if (nowLocked && !wasLocked) {
                [self showHudTemporarily];
                [self showToast:@"🔒 被控端已锁屏（macOS 安全输入下可能无法直接输入密码）" duration:5.0];
            } else if (!nowLocked && wasLocked) {
                [self showToast:@"🔓 被控端已解锁，画面已恢复" duration:2.5];
            }
            [self updateTelemetryText];
        }
    };

    self.network.onTransportModeChanged = ^(BOOL usingUDP) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        LDLogInfo(@"Transport mode changed: %@", usingUDP ? @"UDP" : @"TCP");
        [self updateTelemetryText];
    };

    self.clipboardSync.onLocalChange = ^(uint8_t kind, NSData *content) {
        [weakSelf.network sendClipboardKind:kind content:content];
    };

    self.grabber.onKeyPayload = ^(LDKeyPayload key) {
        [weakSelf.network sendKey:&key];
    };

    self.grabber.onGrabStateChanged = ^(BOOL active, BOOL needsPerm) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self refreshHudButtons];
        if (needsPerm) {
            [self showToast:@"请在 系统偏好设置 → 安全性与隐私 → 辅助功能 勾选 LanDeskClient 后再开启 ⌘⇥ 穿透" duration:5.0];
        } else {
            [self showToast:(active ? @"快捷键穿透已开启（按 Ctrl+Option+Cmd+G 释放）" : @"快捷键穿透已关闭") duration:2.5];
        }
    };
}

#pragma mark - Launcher Window

- (void)buildLauncherWindow {
    NSRect frame = NSMakeRect(0, 0, 500, 480);
    self.launcherWindow = [[NSWindow alloc] initWithContentRect:frame
                                                      styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable)
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
    self.launcherWindow.title = @"LanDesk · 局域网极速远程桌面";
    [self.launcherWindow center];

    NSView *root = self.launcherWindow.contentView;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;

    NSTextField *title = [NSTextField labelWithString:@"LanDesk 局域网直连"];
    title.font = [NSFont systemFontOfSize:20 weight:NSFontWeightBold];
    title.frame = NSMakeRect(24, 430, 320, 26);
    [root addSubview:title];

    NSTextField *sub = [NSTextField labelWithString:@"开源免费的 macOS 局域网原生远程桌面 · TLS 加密 · H.264 硬件解码 · 支持老 Intel Mac"];
    sub.font = [NSFont systemFontOfSize:11.5];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.frame = NSMakeRect(24, 408, 452, 18);
    [root addSubview:sub];

    NSTextField *discLbl = [NSTextField labelWithString:@"局域网自动发现（双击或选中后连接）："];
    discLbl.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    discLbl.frame = NSMakeRect(24, 376, 300, 18);
    [root addSubview:discLbl];

    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(24, 268, 452, 102)];
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;

    self.hostsTable = [[NSTableView alloc] initWithFrame:scroll.bounds];
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:@"host"];
    col.width = 430;
    [self.hostsTable addTableColumn:col];
    self.hostsTable.headerView = nil;
    self.hostsTable.dataSource = self;
    self.hostsTable.delegate = self;
    self.hostsTable.rowHeight = 28;
    self.hostsTable.target = self;
    self.hostsTable.doubleAction = @selector(onDoubleClickHost);
    scroll.documentView = self.hostsTable;
    [root addSubview:scroll];

    // Manual IP + Port + PIN
    NSTextField *ipLbl = [NSTextField labelWithString:@"手动 IP（可选，留空用上方选中主机）"];
    ipLbl.font = [NSFont systemFontOfSize:11.5];
    ipLbl.textColor = NSColor.secondaryLabelColor;
    ipLbl.frame = NSMakeRect(24, 240, 250, 16);
    [root addSubview:ipLbl];

    self.ipField = [[NSTextField alloc] initWithFrame:NSMakeRect(24, 212, 232, 24)];
    self.ipField.placeholderString = @"例如 192.168.1.20";
    self.ipField.stringValue = [ud stringForKey:kPrefHostIP] ?: @"";
    [root addSubview:self.ipField];

    NSTextField *portLbl = [NSTextField labelWithString:@"端口"];
    portLbl.font = [NSFont systemFontOfSize:11.5];
    portLbl.textColor = NSColor.secondaryLabelColor;
    portLbl.frame = NSMakeRect(268, 240, 60, 16);
    [root addSubview:portLbl];

    self.portField = [[NSTextField alloc] initWithFrame:NSMakeRect(268, 212, 74, 24)];
    NSInteger savedPort = [ud integerForKey:kPrefPort];
    self.portField.stringValue = (savedPort > 0) ? [NSString stringWithFormat:@"%ld", (long)savedPort] : @"47890";
    [root addSubview:self.portField];

    NSTextField *pinLbl = [NSTextField labelWithString:@"6 位配对码"];
    pinLbl.font = [NSFont systemFontOfSize:11.5];
    pinLbl.textColor = NSColor.secondaryLabelColor;
    pinLbl.frame = NSMakeRect(354, 240, 100, 16);
    [root addSubview:pinLbl];

    self.pinField = [[NSTextField alloc] initWithFrame:NSMakeRect(354, 212, 122, 24)];
    self.pinField.placeholderString = @"6位数字/留空审批";
    self.pinField.stringValue = [ud stringForKey:kPrefPin] ?: @"";
    [root addSubview:self.pinField];

    // Quality options
    NSTextField *qLbl = [NSTextField labelWithString:@"初始画质："];
    qLbl.font = [NSFont systemFontOfSize:12];
    qLbl.frame = NSMakeRect(24, 168, 70, 20);
    [root addSubview:qLbl];

    self.bitratePopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(92, 164, 152, 26) pullsDown:NO];
    [self.bitratePopup addItemsWithTitles:@[@"10 Mbps（清凉省电）", @"15 Mbps（省流）", @"25 Mbps（流畅推荐）", @"35 Mbps（锐利）", @"50 Mbps（无损内网）"]];
    NSInteger bIdx = [ud objectForKey:kPrefBitrateIdx] ? [ud integerForKey:kPrefBitrateIdx] : 2;
    [self.bitratePopup selectItemAtIndex:MAX(0, MIN(4, bIdx))];
    [root addSubview:self.bitratePopup];

    self.fpsControl = [NSSegmentedControl segmentedControlWithLabels:@[@"30 fps", @"60 fps"]
                                                        trackingMode:NSSegmentSwitchTrackingSelectOne
                                                              target:nil
                                                              action:nil];
    self.fpsControl.frame = NSMakeRect(258, 164, 118, 26);
    NSInteger fIdx = [ud objectForKey:kPrefFpsIdx] ? [ud integerForKey:kPrefFpsIdx] : 1;
    self.fpsControl.selectedSegment = (fIdx == 0) ? 0 : 1;
    [root addSubview:self.fpsControl];

    self.audioCheck = [NSButton checkboxWithTitle:@"同步声音" target:nil action:nil];
    self.audioCheck.frame = NSMakeRect(386, 173, 94, 20);
    self.audioCheck.state = ([ud objectForKey:kPrefAudioOn] ? [ud boolForKey:kPrefAudioOn] : YES) ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:self.audioCheck];

    self.autoFullCheck = [NSButton checkboxWithTitle:@"连接后自动全屏" target:nil action:nil];
    self.autoFullCheck.frame = NSMakeRect(24, 140, 140, 20);
    self.autoFullCheck.state = ([ud objectForKey:kPrefAutoFull] ? [ud boolForKey:kPrefAutoFull] : YES) ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:self.autoFullCheck];

    self.trustDeviceCheck = [NSButton checkboxWithTitle:@"记住并信任这台主机（下次免输配对码）" target:nil action:nil];
    self.trustDeviceCheck.frame = NSMakeRect(172, 140, 304, 20);
    self.trustDeviceCheck.state = ([ud objectForKey:kPrefTrustDevice] ? [ud boolForKey:kPrefTrustDevice] : YES) ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:self.trustDeviceCheck];

    self.sessionFillScreen = [ud objectForKey:kPrefFillScreen] ? [ud boolForKey:kPrefFillScreen] : NO;
    self.sessionCoolMode = [ud boolForKey:kPrefCoolMode];

    // Connect Button + Status
    self.connectBtn = [NSButton buttonWithTitle:@"立即连接远程 Mac" target:self action:@selector(onConnectClicked)];
    self.connectBtn.frame = NSMakeRect(24, 96, 452, 42);
    self.connectBtn.bezelStyle = NSBezelStyleRounded;
    self.connectBtn.keyEquivalent = @"\r";
    [root addSubview:self.connectBtn];

    self.launcherStatus = [NSTextField labelWithString:@"提示：被控端需先打开 LanDeskHost；可填 6 位配对码或留空并在对方屏幕点击「允许」；支持拖文件互传。"];
    self.launcherStatus.font = [NSFont systemFontOfSize:11.5];
    self.launcherStatus.textColor = NSColor.secondaryLabelColor;
    self.launcherStatus.lineBreakMode = NSLineBreakByWordWrapping;
    self.launcherStatus.frame = NSMakeRect(24, 26, 452, 54);
    [root addSubview:self.launcherStatus];
    self.launcherWindow.initialFirstResponder = self.pinField;
}

#pragma mark - NSTableView DataSource / Delegate

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)self.discoveredHosts.count;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row {
    NSTextField *cell = [tableView makeViewWithIdentifier:@"HostCell" owner:self];
    if (!cell) {
        cell = [NSTextField labelWithString:@""];
        cell.identifier = @"HostCell";
        cell.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    }
    LDDiscoveredHost *h = self.discoveredHosts[row];
    cell.stringValue = [NSString stringWithFormat:@"●  %@  (局域网 Bonjour 在线)", h.name];
    return cell;
}

- (void)onDoubleClickHost {
    if (self.hostsTable.selectedRow >= 0) {
        self.ipField.stringValue = @"";
        [self onConnectClicked];
    }
}

#pragma mark - Connect Action

- (int)selectedBitrateMbps {
    const int vals[5] = {10, 15, 25, 35, 50};
    NSInteger idx = MAX(0, MIN(4, self.bitratePopup.indexOfSelectedItem));
    return vals[idx];
}

- (void)updateClientBackingResolution {
    NSScreen *scr = self.launcherWindow.screen ?: NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    if (scr) {
        CGFloat scale = MAX(1.0, scr.backingScaleFactor);
        self.network.clientPixelWidth = (int)llround(scr.frame.size.width * scale);
        self.network.clientPixelHeight = (int)llround(scr.frame.size.height * scale);
    }
}

- (void)onConnectClicked {
    NSString *manualIP = [self.ipField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSString *pin = [self.pinField.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    int port = self.portField.intValue;
    if (port <= 0 || port > 65535) port = LD_DEFAULT_PORT;

    int mbps = [self selectedBitrateMbps];
    int fps = (self.fpsControl.selectedSegment == 0) ? 30 : 60;
    BOOL audioOn = (self.audioCheck.state == NSControlStateValueOn);

    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    [ud setObject:manualIP forKey:kPrefHostIP];
    [ud setInteger:port forKey:kPrefPort];
    [ud setObject:pin forKey:kPrefPin];
    [ud setInteger:self.bitratePopup.indexOfSelectedItem forKey:kPrefBitrateIdx];
    [ud setInteger:self.fpsControl.selectedSegment forKey:kPrefFpsIdx];
    [ud setBool:audioOn forKey:kPrefAudioOn];
    [ud setBool:(self.autoFullCheck.state == NSControlStateValueOn) forKey:kPrefAutoFull];

    BOOL trustOn = (self.trustDeviceCheck.state == NSControlStateValueOn);
    [ud setBool:trustOn forKey:kPrefTrustDevice];
    self.network.trustThisDevice = trustOn;

    self.sessionAudioMuted = !audioOn;
    self.userInitiatedDisconnect = NO;
    self.sessionWasEstablished = NO;
    self.reconnectAttempts = 0;
    self.autoCoolAppliedForSW = NO;
    self.remoteScreenLocked = NO;
    self.remoteSecureInput = NO;
    if (self.sessionCoolMode) {
        mbps = 10;
        fps = 30;
    }
    self.lastManualHost = manualIP;
    self.lastManualPort = (uint16_t)port;
    self.lastPin = pin;
    self.lastBitrateMbps = mbps;
    self.lastFps = fps;
    self.lastAudioOn = audioOn;
    [self updateClientBackingResolution];
    self.network.requestedMaxCaptureWidth = self.sessionCoolMode ? 1920 : 0;

    if (manualIP.length > 0) {
        self.lastEndpoint = nil;
        self.connectBtn.enabled = NO;
        self.launcherStatus.textColor = NSColor.systemBlueColor;
        self.launcherStatus.stringValue = [NSString stringWithFormat:@"正在连接 %@:%d ...", manualIP, port];
        [self.network connectToHost:manualIP port:(uint16_t)port pin:pin bitrateMbps:mbps fps:fps audioEnabled:audioOn];
        return;
    }

    NSInteger row = self.hostsTable.selectedRow;
    if (row >= 0 && row < (NSInteger)self.discoveredHosts.count) {
        LDDiscoveredHost *target = self.discoveredHosts[row];
        self.lastEndpoint = target.endpoint;
        self.connectBtn.enabled = NO;
        self.launcherStatus.textColor = NSColor.systemBlueColor;
        self.launcherStatus.stringValue = [NSString stringWithFormat:@"正在连接 %@ ...", target.name];
        [self.network connectToEndpoint:target.endpoint pin:pin bitrateMbps:mbps fps:fps audioEnabled:audioOn];
        return;
    }

    self.launcherStatus.textColor = NSColor.systemOrangeColor;
    self.launcherStatus.stringValue = @"未发现局域网主机，请确认被控端 Mac 已运行 LanDeskHost，或直接输入局域网 IP。";
}

#pragma mark - Session Window & HUD

- (void)openSessionWindowWithResolution:(CGSize)remoteRes {
    if (!self.sessionWindow) {
        [self buildSessionWindow];
    }

    NSData *queuedCfg = nil;
    @synchronized(self) {
        queuedCfg = self.pendingVideoConfig;
        self.pendingVideoConfig = nil;
    }
    if (queuedCfg) {
        [self.videoView applyVideoConfig:queuedCfg];
    }
    self.heartbeatTicks = 0;

    self.videoView.remoteResolution = remoteRes;
    self.videoView.fillScreen = self.sessionFillScreen;
    self.videoView.hideLocalCursor = self.sessionRemoteCursor;
    self.sessionWindow.title = [NSString stringWithFormat:@"LanDesk · %@", self.remoteHostName];
    [self.hudBitratePopup selectItemAtIndex:self.bitratePopup.indexOfSelectedItem];
    if (remoteRes.width >= 3400) {
        [self.hudResPopup selectItemAtIndex:3];
    } else if (remoteRes.width >= 2700) {
        [self.hudResPopup selectItemAtIndex:2];
    } else if (remoteRes.width >= 2400) {
        [self.hudResPopup selectItemAtIndex:1];
    } else {
        [self.hudResPopup selectItemAtIndex:0];
    }

    self.audioPlayer.muted = self.sessionAudioMuted;
    if (!self.sessionAudioMuted) {
        [self.audioPlayer start];
    }
    self.clipboardSync.enabled = self.sessionClipboardOn;
    [self.clipboardSync start];
    self.grabber.targetWindow = self.sessionWindow;

    [self refreshHudButtons];
    [self updateTelemetryText];

    [self.launcherWindow orderOut:nil];
    [self.sessionWindow makeKeyAndOrderFront:nil];
    [self.sessionWindow makeFirstResponder:self.videoView];
    if (self.autoFullCheck.state == NSControlStateValueOn &&
        (self.sessionWindow.styleMask & NSWindowStyleMaskFullScreen) == 0) {
        [self.sessionWindow toggleFullScreen:nil];
    }
    [self showHudTemporarily];
}

- (void)buildSessionWindow {
    NSScreen *scr = NSScreen.mainScreen ?: NSScreen.screens.firstObject;
    NSRect sf = scr ? scr.visibleFrame : NSMakeRect(0, 0, 1280, 800);
    CGFloat w = MIN(1200, sf.size.width * 0.88);
    CGFloat h = w * 10.0 / 16.0;
    if (h > sf.size.height * 0.88) {
        h = sf.size.height * 0.88;
        w = h * 16.0 / 10.0;
    }

    self.sessionWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, w, h)
                                                     styleMask:(NSWindowStyleMaskTitled |
                                                                NSWindowStyleMaskClosable |
                                                                NSWindowStyleMaskMiniaturizable |
                                                                NSWindowStyleMaskResizable)
                                                       backing:NSBackingStoreBuffered
                                                         defer:NO];
    self.sessionWindow.delegate = self;
    self.sessionWindow.acceptsMouseMovedEvents = YES;
    self.sessionWindow.collectionBehavior = NSWindowCollectionBehaviorFullScreenPrimary;
    [self.sessionWindow center];

    NSView *container = self.sessionWindow.contentView;
    self.videoView = [[LDVideoView alloc] initWithFrame:container.bounds];
    self.videoView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    [container addSubview:self.videoView];

    __weak typeof(self) weakSelf = self;
    self.videoView.onMousePayload = ^(LDMousePayload p) {
        [weakSelf.network sendMouse:&p];
    };
    self.videoView.onKeyPayload = ^(LDKeyPayload k) {
        [weakSelf.network sendKey:&k];
    };
    self.videoView.onNeedKeyframe = ^{
        [weakSelf.network sendControlJSON:@{@"cmd": @"requestKeyframe"}];
    };
    self.videoView.onStatsUpdated = ^(int fps, double mbps) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.currentFps = fps;
        self.currentMbps = mbps;
        [self updateTelemetryText];
        self.heartbeatTicks += 1;
        if (self.heartbeatTicks % 10 == 0) {
            LDLogInfo(@"heartbeat fps=%d mbps=%.1f rtt=%.1fms hw=%d tx=%s fec=%llu drop=%llu locked=%d",
                      fps, mbps, self.currentRttMs, self.videoView.usingHardwareDecode,
                      self.network.usingUDPTransport ? "udp" : "tcp",
                      self.network.udpFecRecovered, self.network.udpDroppedFrames,
                      self.remoteScreenLocked);
        }
    };
    self.videoView.onMouseNearTop = ^(BOOL nearTop) {
        if (nearTop) {
            [weakSelf showHudTemporarily];
        }
    };
    self.videoView.onDecodeModeChanged = ^(BOOL usingHardware) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self updateTelemetryText];
        if (!usingHardware && !self.autoCoolAppliedForSW) {
            self.autoCoolAppliedForSW = YES;
            if (!self.sessionCoolMode) {
                [self applyCoolModeEnabled:YES persist:NO showDefaultToast:NO];
            }
            [self showHudTemporarily];
            [self showToast:@"⚠️ 当前为 CPU 软解 (SW)，已自动开启清凉模式（1080p·30fps·10M）防发热" duration:5.0];
        }
    };
    self.videoView.onFilesDropped = ^(NSArray<NSURL *> *urls) {
        for (NSURL *u in urls) {
            [weakSelf.network sendFileAtURL:u progress:^(NSString *name, double frac) {
                [weakSelf showToast:[NSString stringWithFormat:@"正在传输 %@  %.0f%%", name, frac * 100.0] duration:3.0];
            } completion:^(BOOL ok, NSString *msg) {
                NSString *text = ok
                    ? [NSString stringWithFormat:@"已保存到远端：下载/LanDesk Transfers/%@", msg]
                    : [NSString stringWithFormat:@"传输失败：%@", msg];
                [weakSelf showToast:text duration:4.0];
            }];
        }
    };

    // Floating Translucent Top HUD
    self.hudBar = [[NSVisualEffectView alloc] initWithFrame:NSMakeRect(0, h - 46, 760, 38)];
    self.hudBar.material = NSVisualEffectMaterialHUDWindow;
    self.hudBar.blendingMode = NSVisualEffectBlendingModeWithinWindow;
    self.hudBar.state = NSVisualEffectStateActive;
    self.hudBar.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    self.hudBar.wantsLayer = YES;
    self.hudBar.layer.cornerRadius = 12;
    self.hudBar.layer.masksToBounds = YES;
    self.hudBar.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:self.hudBar];

    NSStackView *hudStack = [[NSStackView alloc] init];
    hudStack.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    hudStack.alignment = NSLayoutAttributeCenterY;
    hudStack.spacing = 3;
    hudStack.edgeInsets = NSEdgeInsetsMake(4, 8, 4, 8);
    hudStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.hudBar addSubview:hudStack];

    [NSLayoutConstraint activateConstraints:@[
        [self.hudBar.topAnchor constraintEqualToAnchor:container.topAnchor constant:10],
        [self.hudBar.centerXAnchor constraintEqualToAnchor:container.centerXAnchor],
        [self.hudBar.widthAnchor constraintLessThanOrEqualToAnchor:container.widthAnchor constant:-16],
        [self.hudBar.heightAnchor constraintEqualToConstant:36],
        [hudStack.leadingAnchor constraintEqualToAnchor:self.hudBar.leadingAnchor],
        [hudStack.trailingAnchor constraintEqualToAnchor:self.hudBar.trailingAnchor],
        [hudStack.topAnchor constraintEqualToAnchor:self.hudBar.topAnchor],
        [hudStack.bottomAnchor constraintEqualToAnchor:self.hudBar.bottomAnchor]
    ]];

    self.hudTelemetry = [NSTextField labelWithString:@"● 连接中..."];
    self.hudTelemetry.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
    self.hudTelemetry.textColor = NSColor.whiteColor;
    self.hudTelemetry.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [self.hudTelemetry setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow forOrientation:NSLayoutConstraintOrientationHorizontal];
    [hudStack addArrangedSubview:self.hudTelemetry];

    self.hudGrabBtn = [NSButton buttonWithTitle:@"⌘⇥:关" target:self action:@selector(toggleGrabMode)];
    self.hudGrabBtn.bezelStyle = NSBezelStyleRounded;
    self.hudGrabBtn.controlSize = NSControlSizeSmall;
    self.hudGrabBtn.toolTip = @"快捷键穿透（Command+Tab 等系统热键直接发往远端，按 Ctrl+Option+Cmd+G 释放）";
    [hudStack addArrangedSubview:self.hudGrabBtn];

    self.hudAudioBtn = [NSButton buttonWithTitle:@"🔊" target:self action:@selector(toggleAudio)];
    self.hudAudioBtn.bezelStyle = NSBezelStyleRounded;
    self.hudAudioBtn.controlSize = NSControlSizeSmall;
    [hudStack addArrangedSubview:self.hudAudioBtn];

    self.hudBitratePopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.hudBitratePopup addItemsWithTitles:@[@"10M", @"15M", @"25M", @"35M", @"50M"]];
    self.hudBitratePopup.controlSize = NSControlSizeSmall;
    self.hudBitratePopup.target = self;
    self.hudBitratePopup.action = @selector(changeHudBitrate);
    [hudStack addArrangedSubview:self.hudBitratePopup];

    self.hudFpsBtn = [NSButton buttonWithTitle:@"60fps" target:self action:@selector(toggleHudFps)];
    self.hudFpsBtn.bezelStyle = NSBezelStyleRounded;
    self.hudFpsBtn.controlSize = NSControlSizeSmall;
    self.hudFpsBtn.toolTip = @"在 60fps 与 30fps 之间切换（保留当前分辨率，30fps 更省电降温）";
    [hudStack addArrangedSubview:self.hudFpsBtn];

    self.hudCoolBtn = [NSButton buttonWithTitle:@"❄️清凉" target:self action:@selector(toggleCoolMode)];
    self.hudCoolBtn.bezelStyle = NSBezelStyleRounded;
    self.hudCoolBtn.controlSize = NSControlSizeSmall;
    self.hudCoolBtn.toolTip = @"一键切换 1080/1200p · 30fps · 10M 清凉省电模式";
    [hudStack addArrangedSubview:self.hudCoolBtn];

    self.hudResPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    [self.hudResPopup addItemsWithTitles:@[@"1080p", @"2560p", @"2880p", @"4K"]];
    self.hudResPopup.controlSize = NSControlSizeSmall;
    self.hudResPopup.target = self;
    self.hudResPopup.action = @selector(changeHudResolution);
    [hudStack addArrangedSubview:self.hudResPopup];

    self.hudDisplayPopup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    self.hudDisplayPopup.controlSize = NSControlSizeSmall;
    self.hudDisplayPopup.target = self;
    self.hudDisplayPopup.action = @selector(changeHudDisplay);
    self.hudDisplayPopup.hidden = YES;
    [hudStack addArrangedSubview:self.hudDisplayPopup];

    self.hudVirtualDisplayBtn = [NSButton buttonWithTitle:@"虚拟屏:关" target:self action:@selector(toggleVirtualDisplay)];
    self.hudVirtualDisplayBtn.bezelStyle = NSBezelStyleRounded;
    self.hudVirtualDisplayBtn.controlSize = NSControlSizeSmall;
    self.hudVirtualDisplayBtn.toolTip = @"切换自适应 Retina 虚拟屏（无黑边匹配主控端比例）";
    [hudStack addArrangedSubview:self.hudVirtualDisplayBtn];

    self.hudFillBtn = [NSButton buttonWithTitle:@"适应" target:self action:@selector(toggleFillScreen)];
    self.hudFillBtn.bezelStyle = NSBezelStyleRounded;
    self.hudFillBtn.controlSize = NSControlSizeSmall;
    self.hudFillBtn.toolTip = @"在等比适应与铺满全屏之间切换";
    [hudStack addArrangedSubview:self.hudFillBtn];

    self.hudFullscreenBtn = [NSButton buttonWithTitle:@"全屏" target:self action:@selector(toggleFullscreen)];
    self.hudFullscreenBtn.bezelStyle = NSBezelStyleRounded;
    self.hudFullscreenBtn.controlSize = NSControlSizeSmall;
    [hudStack addArrangedSubview:self.hudFullscreenBtn];

    self.hudClipboardBtn = [NSButton buttonWithTitle:@"剪贴板:开" target:self action:@selector(toggleClipboard)];
    self.hudClipboardBtn.bezelStyle = NSBezelStyleRounded;
    self.hudClipboardBtn.controlSize = NSControlSizeSmall;
    self.hudClipboardBtn.toolTip = @"双向剪贴板同步开关";
    [hudStack addArrangedSubview:self.hudClipboardBtn];

    self.hudCursorBtn = [NSButton buttonWithTitle:@"本地光标" target:self action:@selector(toggleRemoteCursor)];
    self.hudCursorBtn.bezelStyle = NSBezelStyleRounded;
    self.hudCursorBtn.controlSize = NSControlSizeSmall;
    self.hudCursorBtn.toolTip = @"在 0 延迟本地光标与远端系统光标之间切换";
    [hudStack addArrangedSubview:self.hudCursorBtn];

    NSButton *refreshBtn = [NSButton buttonWithTitle:@"↻" target:self action:@selector(requestKeyframeNow)];
    refreshBtn.bezelStyle = NSBezelStyleRounded;
    refreshBtn.controlSize = NSControlSizeSmall;
    [hudStack addArrangedSubview:refreshBtn];

    NSButton *discBtn = [NSButton buttonWithTitle:@"断开" target:self action:@selector(disconnectSession)];
    discBtn.bezelStyle = NSBezelStyleRounded;
    discBtn.controlSize = NSControlSizeSmall;
    [hudStack addArrangedSubview:discBtn];

    // Toast overlay bottom-right
    self.toastLabel = [NSTextField labelWithString:@""];
    self.toastLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    self.toastLabel.textColor = NSColor.whiteColor;
    self.toastLabel.alignment = NSTextAlignmentCenter;
    self.toastLabel.wantsLayer = YES;
    self.toastLabel.layer.backgroundColor = [NSColor colorWithCalibratedWhite:0.08 alpha:0.84].CGColor;
    self.toastLabel.layer.cornerRadius = 10;
    self.toastLabel.hidden = YES;
    self.toastLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:self.toastLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.toastLabel.trailingAnchor constraintEqualToAnchor:container.trailingAnchor constant:-16],
        [self.toastLabel.bottomAnchor constraintEqualToAnchor:container.bottomAnchor constant:-16],
        [self.toastLabel.heightAnchor constraintEqualToConstant:30],
        [self.toastLabel.widthAnchor constraintGreaterThanOrEqualToConstant:200]
    ]];
}

- (void)windowWillClose:(NSNotification *)notification {
    if (notification.object == self.sessionWindow) {
        [self disconnectSession];
    }
}

- (void)windowDidBecomeKey:(NSNotification *)notification {
    if (notification.object == self.sessionWindow && self.videoView) {
        [self.sessionWindow makeFirstResponder:self.videoView];
        self.videoView.hideLocalCursor = self.sessionRemoteCursor;
    }
}

- (void)releaseRemoteModifiers {
    [self.videoView resetModifierState];
    LDKeyPayload k = { .subtype = LDKeyFlagsChanged, .isRepeat = 0, .keyCode = 0, .modifiers = 0 };
    [self.network sendKey:&k];
}

- (void)windowDidResignKey:(NSNotification *)notification {
    if (notification.object == self.sessionWindow) {
        self.videoView.hideLocalCursor = NO;
        [self releaseRemoteModifiers];
        if (self.grabber.grabActive) {
            [self.grabber setGrabEnabled:NO];
        }
    }
}

- (void)windowDidEnterFullScreen:(NSNotification *)notification {
    if (notification.object == self.sessionWindow) {
        [self refreshHudButtons];
        [self restoreVideoFocus];
    }
}

- (void)windowDidExitFullScreen:(NSNotification *)notification {
    if (notification.object == self.sessionWindow) {
        [self refreshHudButtons];
        [self restoreVideoFocus];
    }
}

- (void)teardownSessionAndShowLauncherWithMessage:(NSString *)msg {
    self.videoView.hideLocalCursor = NO;
    [self.grabber stop];
    [self.clipboardSync stop];
    [self.audioPlayer stop];
    [self.hudHideTimer invalidate];
    self.hudHideTimer = nil;

    [self.sessionWindow orderOut:nil];
    self.connectBtn.enabled = YES;
    self.launcherStatus.textColor = NSColor.secondaryLabelColor;
    self.launcherStatus.stringValue = msg;
    [self.launcherWindow makeKeyAndOrderFront:nil];
}

#pragma mark - HUD Actions & Feedback

- (void)showHudTemporarily {
    self.hudBar.state = NSVisualEffectStateActive;
    self.hudBar.alphaValue = 1.0;
    self.hudBar.hidden = NO;
    [self updateTelemetryText];
    [self.hudHideTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.hudHideTimer = [NSTimer scheduledTimerWithTimeInterval:3.2 repeats:NO block:^(NSTimer *timer) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSPoint loc = [self.sessionWindow mouseLocationOutsideOfEventStream];
        if (self.sessionWindow.contentView && (self.sessionWindow.contentView.bounds.size.height - loc.y) <= 72.0) {
            [self showHudTemporarily];
            return;
        }
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.25;
            self.hudBar.animator.alphaValue = 0.0;
        } completionHandler:^{
            if (self.hudBar.alphaValue < 0.05) {
                self.hudBar.state = NSVisualEffectStateInactive;
                self.hudBar.hidden = YES;
            }
        }];
    }];
}

- (void)showToast:(NSString *)msg duration:(NSTimeInterval)sec {
    self.toastLabel.stringValue = [NSString stringWithFormat:@"  %@  ", msg];
    self.toastLabel.hidden = NO;
    [self.toastHideTimer invalidate];
    __weak typeof(self) weakSelf = self;
    self.toastHideTimer = [NSTimer scheduledTimerWithTimeInterval:sec repeats:NO block:^(NSTimer *timer) {
        weakSelf.toastLabel.hidden = YES;
    }];
}

- (void)updateTelemetryText {
    if (self.hudBar.hidden) return;
    NSString *decTag = self.videoView.usingHardwareDecode ? @"HW" : @"SW";
    NSString *txTag = self.network.usingUDPTransport ? @"UDP" : @"TCP";
    NSString *host = self.remoteHostName ?: @"远程 Mac";
    if ([host hasSuffix:@".local"] && host.length > 6) {
        host = [host substringToIndex:(host.length - 6)];
    }
    NSString *lockSuffix = self.remoteScreenLocked ? @" | 🔒已锁屏" : (self.remoteSecureInput ? @" | 🔐安全输入" : @"");
    self.hudTelemetry.stringValue = [NSString stringWithFormat:@"🔒 %@ | %.0f ms | %d fps | %.1f Mbps | %@ · %@%@",
                                     host,
                                     self.currentRttMs,
                                     self.currentFps,
                                     self.currentMbps,
                                     decTag,
                                     txTag,
                                     lockSuffix];
}

- (void)refreshHudButtons {
    self.hudGrabBtn.title = self.grabber.grabActive ? @"⌘⇥:开" : @"⌘⇥:关";
    self.hudAudioBtn.title = self.sessionAudioMuted ? @"🔇" : @"🔊";
    self.hudFpsBtn.title = (self.sessionFps == 30) ? @"30fps" : @"60fps";
    self.hudCoolBtn.title = self.sessionCoolMode ? @"❄️清凉:开" : @"❄️清凉";
    self.hudVirtualDisplayBtn.title = self.sessionVirtualDisplay ? @"虚拟屏:开" : @"虚拟屏:关";
    self.hudFillBtn.title = self.sessionFillScreen ? @"铺满" : @"适应";
    BOOL inFull = (self.sessionWindow.styleMask & NSWindowStyleMaskFullScreen) != 0;
    self.hudFullscreenBtn.title = inFull ? @"退出全屏" : @"全屏";
    self.hudClipboardBtn.title = self.sessionClipboardOn ? @"剪贴板:开" : @"剪贴板:关";
    self.hudCursorBtn.title = self.sessionRemoteCursor ? @"远端光标" : @"本地光标";

    if (self.remoteDisplays.count > 1) {
        [self.hudDisplayPopup removeAllItems];
        NSInteger selectIdx = 0;
        for (NSInteger i = 0; i < (NSInteger)self.remoteDisplays.count; i++) {
            NSDictionary *d = self.remoteDisplays[i];
            NSString *name = d[@"name"] ?: [NSString stringWithFormat:@"显示器 %ld", (long)(i + 1)];
            uint32_t did = [d[@"id"] unsignedIntValue];
            [self.hudDisplayPopup addItemWithTitle:[NSString stringWithFormat:@"屏%ld: %@", (long)(i + 1), name]];
            if (did == self.activeDisplayId) {
                selectIdx = i;
            }
        }
        [self.hudDisplayPopup selectItemAtIndex:selectIdx];
        self.hudDisplayPopup.hidden = NO;
    } else {
        self.hudDisplayPopup.hidden = YES;
    }
}

- (void)restoreVideoFocus {
    if (self.sessionWindow && self.videoView) {
        [self.sessionWindow makeFirstResponder:self.videoView];
    }
}

- (void)toggleGrabMode {
    [self.grabber setGrabEnabled:!self.grabber.grabActive];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)toggleAudio {
    self.sessionAudioMuted = !self.sessionAudioMuted;
    self.audioPlayer.muted = self.sessionAudioMuted;
    if (!self.sessionAudioMuted) {
        [self.audioPlayer start];
    }
    [self.network sendControlJSON:@{@"cmd": @"setAudio", @"enabled": @(!self.sessionAudioMuted)}];
    [self refreshHudButtons];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)changeHudBitrate {
    const int vals[5] = {10, 15, 25, 35, 50};
    NSInteger idx = MAX(0, MIN(4, self.hudBitratePopup.indexOfSelectedItem));
    self.sessionCoolMode = NO;
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kPrefCoolMode];
    [self.network sendControlJSON:@{@"cmd": @"setQuality", @"bitrateMbps": @(vals[idx])}];
    [self refreshHudButtons];
    [self showToast:[NSString stringWithFormat:@"码率已切换至 %d Mbps", vals[idx]] duration:2.0];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)toggleHudFps {
    self.sessionFps = (self.sessionFps == 30) ? 60 : 30;
    self.sessionCoolMode = NO;
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kPrefCoolMode];
    [self.network sendControlJSON:@{@"cmd": @"setQuality", @"fps": @(self.sessionFps)}];
    [self refreshHudButtons];
    [self showToast:[NSString stringWithFormat:@"帧率已切换至 %d fps（保留当前分辨率）", self.sessionFps] duration:2.2];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)applyCoolModeEnabled:(BOOL)enabled persist:(BOOL)persist showDefaultToast:(BOOL)showToast {
    self.sessionCoolMode = enabled;
    if (persist) {
        [NSUserDefaults.standardUserDefaults setBool:enabled forKey:kPrefCoolMode];
    }
    if (enabled) {
        self.sessionFps = 30;
        [self.hudResPopup selectItemAtIndex:0];
        [self.hudBitratePopup selectItemAtIndex:0];
        [self.network sendControlJSON:@{@"cmd": @"setResolution", @"maxWidth": @1920}];
        [self.network sendControlJSON:@{@"cmd": @"setQuality", @"bitrateMbps": @10, @"fps": @30}];
        if (showToast) {
            [self showToast:@"❄️ 已开启清凉省电模式（1080/1200p · 30fps · 10M，大幅降温）" duration:3.0];
        }
    } else {
        self.sessionFps = 60;
        [self.hudResPopup selectItemAtIndex:1];
        [self.hudBitratePopup selectItemAtIndex:2];
        [self.network sendControlJSON:@{@"cmd": @"setResolution", @"maxWidth": @2560}];
        [self.network sendControlJSON:@{@"cmd": @"setQuality", @"bitrateMbps": @25, @"fps": @60}];
        if (showToast) {
            [self showToast:@"已切回高清流畅模式（2560p · 60fps · 25M）" duration:2.5];
        }
    }
    [self refreshHudButtons];
}

- (void)toggleCoolMode {
    [self applyCoolModeEnabled:!self.sessionCoolMode persist:YES showDefaultToast:YES];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)toggleVirtualDisplay {
    self.sessionVirtualDisplay = !self.sessionVirtualDisplay;
    [self.network sendControlJSON:@{@"cmd": @"setVirtualDisplay", @"enabled": @(self.sessionVirtualDisplay)}];
    [self refreshHudButtons];
    [self showToast:(self.sessionVirtualDisplay ? @"正在切换为自适应 Retina 虚拟屏..." : @"已切回被控端物理显示器") duration:2.5];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)changeHudDisplay {
    NSInteger idx = self.hudDisplayPopup.indexOfSelectedItem;
    if (idx < 0 || idx >= (NSInteger)self.remoteDisplays.count) return;
    NSDictionary *d = self.remoteDisplays[idx];
    uint32_t did = [d[@"id"] unsignedIntValue];
    NSString *name = d[@"name"] ?: @"显示器";
    self.activeDisplayId = did;
    self.sessionVirtualDisplay = NO;
    [self.network sendControlJSON:@{@"cmd": @"selectDisplay", @"displayId": @(did)}];
    [self refreshHudButtons];
    [self showToast:[NSString stringWithFormat:@"已切换至：%@", name] duration:2.2];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)toggleClipboard {
    self.sessionClipboardOn = !self.sessionClipboardOn;
    self.clipboardSync.enabled = self.sessionClipboardOn;
    [self refreshHudButtons];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)changeHudResolution {
    const int widths[4] = {1920, 2560, 2880, 3840};
    NSInteger idx = MAX(0, MIN(3, self.hudResPopup.indexOfSelectedItem));
    self.sessionCoolMode = NO;
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:kPrefCoolMode];
    [self.network sendControlJSON:@{@"cmd": @"setResolution", @"maxWidth": @(widths[idx])}];
    [self refreshHudButtons];
    [self showToast:[NSString stringWithFormat:@"正在切换分辨率宽度至 %dpx...", widths[idx]] duration:2.0];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)toggleFillScreen {
    self.sessionFillScreen = !self.sessionFillScreen;
    self.videoView.fillScreen = self.sessionFillScreen;
    [NSUserDefaults.standardUserDefaults setBool:self.sessionFillScreen forKey:kPrefFillScreen];
    [self refreshHudButtons];
    [self showToast:(self.sessionFillScreen ? @"已铺满全屏（配合自适应虚拟屏无拉伸无黑边）" : @"已切回等比缩放适应") duration:2.5];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)toggleFullscreen {
    [self.sessionWindow toggleFullScreen:nil];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self refreshHudButtons];
        [self restoreVideoFocus];
    });
}

- (void)toggleRemoteCursor {
    self.sessionRemoteCursor = !self.sessionRemoteCursor;
    self.videoView.hideLocalCursor = self.sessionRemoteCursor;
    [self.network sendControlJSON:@{@"cmd": @"setRemoteCursor", @"enabled": @(self.sessionRemoteCursor)}];
    [self refreshHudButtons];
    [self showToast:(self.sessionRemoteCursor ? @"已切换为远端系统光标（本地隐藏防重影）" : @"已切换为 0 延迟本地光标") duration:2.2];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)requestKeyframeNow {
    [self.videoView flushDecoder];
    [self showToast:@"已请求重新同步关键帧" duration:1.5];
    [self restoreVideoFocus];
    [self showHudTemporarily];
}

- (void)disconnectSession {
    self.userInitiatedDisconnect = YES;
    self.sessionWasEstablished = NO;
    self.reconnectAttempts = 0;
    [self releaseRemoteModifiers];
    [self.network disconnect];
    [self teardownSessionAndShowLauncherWithMessage:@"已主动断开远程连接"];
}

@end
