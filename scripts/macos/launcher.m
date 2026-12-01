#import <Cocoa/Cocoa.h>
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

static BOOL portIsListening(uint16_t port) {
  int fd = socket(AF_INET, SOCK_STREAM, 0);
  if (fd < 0) {
    return NO;
  }
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0) {
    close(fd);
    return NO;
  }

  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_len = sizeof(addr);
  addr.sin_family = AF_INET;
  addr.sin_port = htons(port);
  inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr);

  int rc = connect(fd, (struct sockaddr *)&addr, sizeof(addr));
  if (rc == 0) {
    close(fd);
    return YES;
  }
  if (errno != EINPROGRESS) {
    close(fd);
    return NO;
  }

  struct pollfd pfd;
  pfd.fd = fd;
  pfd.events = POLLOUT;
  pfd.revents = 0;

  int prc = poll(&pfd, 1, 500);
  if (prc <= 0) {
    close(fd);
    return NO;
  }

  int soerr = 0;
  socklen_t len = sizeof(soerr);
  BOOL listening =
      (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &len) == 0 && soerr == 0);
  close(fd);
  return listening;
}

static uint16_t envPort(NSString *name, uint16_t fallback) {
  NSString *raw = NSProcessInfo.processInfo.environment[name];
  if (raw.length == 0) {
    return fallback;
  }
  NSScanner *scanner = [NSScanner scannerWithString:raw];
  NSInteger val = 0;
  if ([scanner scanInteger:&val] && scanner.isAtEnd && val > 0 && val <= 65535) {
    return (uint16_t)val;
  }
  return fallback;
}

static NSString *envString(NSString *name, NSString *fallback) {
  NSString *val = NSProcessInfo.processInfo.environment[name];
  return val.length > 0 ? val : fallback;
}

static NSString *augmentedPATH(NSString *current) {
  NSString *wrapped = [NSString stringWithFormat:@":%@:", current ?: @""];
  if ([wrapped containsString:@":/opt/homebrew/bin:"]) {
    return current;
  }
  if (current.length == 0) {
    return @"/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin";
  }
  return [NSString stringWithFormat:@"/opt/homebrew/bin:/usr/local/bin:%@", current];
}

@interface ArtexLaunchToken : NSObject
@property (atomic, assign) BOOL exited;
@end

@implementation ArtexLaunchToken
@end

@interface ArtexAppDelegate : NSObject <NSApplicationDelegate>
@property (nonatomic, copy) NSString *artexRoot;
@property (nonatomic, copy) NSString *binaryPath;
@property (nonatomic, copy) NSString *runScriptPath;
@property (nonatomic, copy) NSString *logDir;
@property (nonatomic, copy) NSString *logFile;
@property (nonatomic, strong) NSURL *uiURL;
@property (nonatomic, assign) uint16_t backendPort;
@property (nonatomic, assign) uint16_t proxyPort;
@property (nonatomic, assign) uint16_t pgPort;
@property (nonatomic, assign) BOOL noBrowser;
@property (nonatomic, assign) BOOL backendReady;
@property (atomic, assign) BOOL terminating;
@property (nonatomic, assign) NSUInteger launchGeneration;
@property (nonatomic, strong) NSTask *pgTask;
@property (nonatomic, strong) NSTask *backendTask;
@property (nonatomic, strong) NSMutableArray<dispatch_source_t> *signalSources;
@end

@implementation ArtexAppDelegate

- (instancetype)init {
  self = [super init];
  if (self) {
    NSString *root = NSProcessInfo.processInfo.environment[@"ARTEX_ROOT"];
    if (root.length == 0) {
      id plistRoot = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"ARTEXRoot"];
      if ([plistRoot isKindOfClass:[NSString class]]) {
        root = plistRoot;
      }
    }
    _artexRoot = root ?: @"";
    _binaryPath = [_artexRoot stringByAppendingPathComponent:@"artex"];
    _runScriptPath = [_artexRoot stringByAppendingPathComponent:@"scripts/macos/artex-app-run.sh"];
    _backendPort = envPort(@"ARTEX_APP_BACKEND_PORT", 8787);
    _proxyPort = envPort(@"ARTEX_APP_PROXY_PORT", 8788);
    _pgPort = envPort(@"ARTEX_DEV_PG_PORT", 5433);
    _noBrowser = [envString(@"ARTEX_APP_NO_BROWSER", @"0") isEqualToString:@"1"];
    NSString *defaultLogDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/ARTEX"];
    _logDir = envString(@"ARTEX_APP_LOG_DIR", defaultLogDir);
    _logFile = envString(@"ARTEX_APP_LOG", [_logDir stringByAppendingPathComponent:@"artex.log"]);
    _uiURL = [NSURL URLWithString:[NSString stringWithFormat:@"http://localhost:%u", _backendPort]];
    _signalSources = [NSMutableArray array];
  }
  return self;
}

- (void)installSignalHandlers {
  int sigs[] = {SIGTERM, SIGINT};
  for (size_t i = 0; i < sizeof(sigs) / sizeof(sigs[0]); i++) {
    int sig = sigs[i];
    signal(sig, SIG_IGN);
    dispatch_source_t src = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_SIGNAL, (uintptr_t)sig, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(src, ^{
      [NSApp terminate:nil];
    });
    dispatch_resume(src);
    [self.signalSources addObject:src];
  }
}

- (void)setupMenus {
  NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@""];
  NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"ARTEX" action:nil keyEquivalent:@""];
  [mainMenu addItem:appItem];

  NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"ARTEX"];
  [appMenu addItemWithTitle:@"Open Web UI" action:@selector(openUI:) keyEquivalent:@"o"];
  [appMenu addItemWithTitle:@"Open Log File" action:@selector(openLog:) keyEquivalent:@"l"];
  [appMenu addItem:[NSMenuItem separatorItem]];
  [appMenu addItemWithTitle:@"Quit ARTEX" action:@selector(terminate:) keyEquivalent:@"q"];

  appItem.submenu = appMenu;
  NSApp.mainMenu = mainMenu;
}

- (NSMenu *)applicationDockMenu:(NSApplication *)sender {
  (void)sender;
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@"ARTEX"];
  [menu addItemWithTitle:@"Open Web UI" action:@selector(openUI:) keyEquivalent:@""];
  [menu addItemWithTitle:@"Open Log File" action:@selector(openLog:) keyEquivalent:@""];
  return menu;
}

- (void)openUI:(id)sender {
  (void)sender;
  if (self.uiURL) {
    [[NSWorkspace sharedWorkspace] openURL:self.uiURL];
  }
}

- (void)openLog:(id)sender {
  (void)sender;
  if (self.logFile.length > 0) {
    [[NSWorkspace sharedWorkspace] openURL:[NSURL fileURLWithPath:self.logFile]];
  }
}

- (void)showFatalAlert:(NSString *)title message:(NSString *)message offerLog:(BOOL)offerLog {
  [NSApp activateIgnoringOtherApps:YES];
  NSAlert *alert = [[NSAlert alloc] init];
  alert.alertStyle = NSAlertStyleCritical;
  alert.messageText = title;
  alert.informativeText = message ?: @"";
  [alert addButtonWithTitle:@"Quit"];
  if (offerLog) {
    [alert addButtonWithTitle:@"Open Log"];
  }
  NSModalResponse resp = [alert runModal];
  if (offerLog && resp == NSAlertSecondButtonReturn) {
    [self openLog:nil];
  }
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
  (void)notification;
  [self installSignalHandlers];
  [self setupMenus];

  NSFileManager *fm = [NSFileManager defaultManager];
  BOOL isDir = NO;
  if (self.artexRoot.length == 0 || ![fm fileExistsAtPath:self.artexRoot isDirectory:&isDir] || !isDir) {
    [self showFatalAlert:@"ARTEX checkout not found"
                 message:[NSString stringWithFormat:@"Expected repository at %@. Re-run scripts/macos/install-launcher.sh.", self.artexRoot]
                offerLog:NO];
    [NSApp terminate:nil];
    return;
  }
  if (![fm isExecutableFileAtPath:self.binaryPath]) {
    [self showFatalAlert:@"The ARTEX binary is missing"
                 message:[NSString stringWithFormat:@"Expected executable at %@. Run scripts/macos/rebuild-artex.sh to build it.", self.binaryPath]
                offerLog:NO];
    [NSApp terminate:nil];
    return;
  }
  if (![fm isExecutableFileAtPath:self.runScriptPath]) {
    [self showFatalAlert:@"Launcher runtime script missing"
                 message:[NSString stringWithFormat:@"Expected executable script at %@.", self.runScriptPath]
                offerLog:NO];
    [NSApp terminate:nil];
    return;
  }

  if (portIsListening(self.backendPort)) {
    if (!self.noBrowser) {
      [self openUI:nil];
    }
    [NSApp terminate:nil];
    return;
  }

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    [self ensurePostgresAndLaunch];
  });
}

- (void)ensurePostgresAndLaunch {
  NSTask *pg = [[NSTask alloc] init];
  pg.executableURL = [NSURL fileURLWithPath:self.runScriptPath];
  pg.arguments = @[@"--ensure-pg"];
  pg.currentDirectoryURL = [NSURL fileURLWithPath:self.artexRoot isDirectory:YES];

  NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
  env[@"PATH"] = augmentedPATH(env[@"PATH"]);
  env[@"ARTEX_ROOT"] = self.artexRoot;
  pg.environment = env;

  NSPipe *errPipe = [NSPipe pipe];
  pg.standardInput = [NSFileHandle fileHandleWithNullDevice];
  pg.standardOutput = [NSFileHandle fileHandleWithNullDevice];
  pg.standardError = errPipe;

  dispatch_sync(dispatch_get_main_queue(), ^{
    if (!self.terminating) {
      self.pgTask = pg;
    }
  });
  if (self.terminating) {
    return;
  }

  NSError *launchErr = nil;
  if (![pg launchAndReturnError:&launchErr]) {
    dispatch_async(dispatch_get_main_queue(), ^{
      self.pgTask = nil;
      if (!self.terminating) {
        [self showFatalAlert:@"PostgreSQL setup failed"
                     message:launchErr.localizedDescription ?: @"Failed to run artex-app-run.sh."
                    offerLog:NO];
        [NSApp terminate:nil];
      }
    });
    return;
  }

  NSData *errData = [[errPipe fileHandleForReading] readDataToEndOfFile];
  [pg waitUntilExit];
  int status = pg.terminationStatus;

  dispatch_sync(dispatch_get_main_queue(), ^{
    self.pgTask = nil;
  });

  if (self.terminating) {
    return;
  }
  if (status != 0) {
    NSString *errText = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
    errText = [errText stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSString *detail = errText.length > 0
        ? [NSString stringWithFormat:@"PostgreSQL could not be started. Is Docker running?\n\n%@", errText]
        : @"PostgreSQL could not be started. Is Docker running?";
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!self.terminating) {
        [self showFatalAlert:@"PostgreSQL is unavailable" message:detail offerLog:NO];
        [NSApp terminate:nil];
      }
    });
    return;
  }

  dispatch_async(dispatch_get_main_queue(), ^{
    if (!self.terminating) {
      [self launchBackend];
    }
  });
}

- (void)launchBackend {
  NSFileManager *fm = [NSFileManager defaultManager];
  [fm createDirectoryAtPath:self.logDir withIntermediateDirectories:YES attributes:nil error:nil];

  int logFD = open([self.logFile fileSystemRepresentation], O_WRONLY | O_CREAT | O_APPEND, 0644);
  if (logFD < 0) {
    [self showFatalAlert:@"Cannot open ARTEX log file"
                 message:[NSString stringWithFormat:@"Failed to open %@: %s", self.logFile, strerror(errno)]
                offerLog:NO];
    [NSApp terminate:nil];
    return;
  }

  NSFileHandle *logHandle = [[NSFileHandle alloc] initWithFileDescriptor:logFD closeOnDealloc:YES];

  NSTask *task = [[NSTask alloc] init];
  task.executableURL = [NSURL fileURLWithPath:self.binaryPath];
  task.currentDirectoryURL = [NSURL fileURLWithPath:self.artexRoot isDirectory:YES];
  task.arguments = @[
    @"-addr", [NSString stringWithFormat:@"127.0.0.1:%u", self.backendPort],
    @"-proxy", [NSString stringWithFormat:@"127.0.0.1:%u", self.proxyPort],
  ];

  NSMutableDictionary *env = [NSProcessInfo.processInfo.environment mutableCopy];
  env[@"PATH"] = augmentedPATH(env[@"PATH"]);
  if ([env[@"ARTEX_PG_DSN"] length] == 0) {
    env[@"ARTEX_PG_DSN"] =
        [NSString stringWithFormat:@"postgres://artex:artex@127.0.0.1:%u/artex?sslmode=disable", self.pgPort];
  }
  task.environment = env;
  task.standardInput = [NSFileHandle fileHandleWithNullDevice];
  task.standardOutput = logHandle;
  task.standardError = logHandle;

  self.launchGeneration += 1;
  NSUInteger gen = self.launchGeneration;
  ArtexLaunchToken *token = [[ArtexLaunchToken alloc] init];
  self.backendReady = NO;

  __weak typeof(self) weakSelf = self;
  task.terminationHandler = ^(NSTask *terminatedTask) {
    token.exited = YES;
    int status = terminatedTask.terminationStatus;
    dispatch_async(dispatch_get_main_queue(), ^{
      __strong typeof(weakSelf) strongSelf = weakSelf;
      if (!strongSelf || strongSelf.terminating || gen != strongSelf.launchGeneration) {
        return;
      }
      strongSelf.backendTask = nil;
      strongSelf.backendReady = NO;
      if (status == 75) {
        [strongSelf launchBackend];
        return;
      }
      if (status == 0) {
        [NSApp terminate:nil];
        return;
      }
      [strongSelf showFatalAlert:[NSString stringWithFormat:@"ARTEX exited unexpectedly (status %d)", status]
                         message:[NSString stringWithFormat:@"Check the log at %@.", strongSelf.logFile]
                        offerLog:YES];
      [NSApp terminate:nil];
    });
  };

  NSError *launchErr = nil;
  if (![task launchAndReturnError:&launchErr]) {
    [self showFatalAlert:@"Failed to launch ARTEX"
                 message:launchErr.localizedDescription ?: self.binaryPath
                offerLog:YES];
    [NSApp terminate:nil];
    return;
  }

  self.backendTask = task;

  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
    for (int i = 0; i < 120; i++) {
      if (self.terminating || token.exited) {
        return;
      }
      if (portIsListening(self.backendPort)) {
        dispatch_async(dispatch_get_main_queue(), ^{
          if (gen == self.launchGeneration && !self.terminating) {
            self.backendReady = YES;
            if (!self.noBrowser) {
              [self openUI:nil];
            }
          }
        });
        return;
      }
      usleep(250000);
    }
  });
}

- (BOOL)applicationShouldHandleReopen:(NSApplication *)sender hasVisibleWindows:(BOOL)flag {
  (void)sender;
  (void)flag;
  if (self.backendReady || portIsListening(self.backendPort)) {
    [self openUI:nil];
  }
  return NO;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
  (void)notification;
  self.terminating = YES;
  if (self.pgTask && self.pgTask.isRunning) {
    [self.pgTask terminate];
  }
  NSTask *task = self.backendTask;
  if (task && task.isRunning) {
    [task terminate];
    for (int i = 0; i < 100 && task.isRunning; i++) {
      usleep(50000);
    }
    if (task.isRunning) {
      pid_t pid = task.processIdentifier;
      if (pid > 0) {
        kill(pid, SIGKILL);
      }
      [task waitUntilExit];
    }
  }
  self.backendTask = nil;
}

@end

int main(int argc, const char *argv[]) {
  (void)argc;
  (void)argv;
  @autoreleasepool {
    NSApplication *app = [NSApplication sharedApplication];
    [app setActivationPolicy:NSApplicationActivationPolicyRegular];
    ArtexAppDelegate *delegate = [[ArtexAppDelegate alloc] init];
    app.delegate = delegate;
    [app run];
  }
  return 0;
}
