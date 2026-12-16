#import <AppKit/AppKit.h>

// Terminal stores its default profile font as an archived NSFont.
// The preference format is private, so treat missing or invalid data as absent.
void knitTerminalFont(char *out, int capacity) {
    @autoreleasepool {
        @try {
            NSDictionary *prefs = [[NSUserDefaults standardUserDefaults]
                persistentDomainForName:@"com.apple.Terminal"];
            NSString *name = prefs[@"Default Window Settings"];
            if (![name isKindOfClass:NSString.class]) return;
            NSData *data = prefs[@"Window Settings"][name][@"Font"];
            if (![data isKindOfClass:NSData.class]) return;
            NSFont *font = [NSKeyedUnarchiver unarchivedObjectOfClass:NSFont.class
                fromData:data error:NULL];
            if (![font.familyName getCString:out maxLength:capacity encoding:NSUTF8StringEncoding])
                out[0] = 0;
        } @catch (NSException *exception) {
            out[0] = 0;
        }
    }
}
