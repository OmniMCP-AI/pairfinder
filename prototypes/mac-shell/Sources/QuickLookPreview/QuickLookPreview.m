#import "QuickLookPreview.h"
#import <QuickLookUI/QLPreviewView.h>
#import <dispatch/dispatch.h>
#import <dlfcn.h>

NSView *PFMakeQuickLookPreview(BOOL compact) {
    static Class previewClass;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // Load the system framework at the first preview and keep it loaded for the life of the app.
        void *framework = dlopen("/System/Library/Frameworks/QuickLookUI.framework/QuickLookUI",
                                 RTLD_LAZY | RTLD_LOCAL);
        if (framework != NULL) {
            previewClass = NSClassFromString(@"QLPreviewView");
        }
    });

    QLPreviewViewStyle style = compact ? QLPreviewViewStyleCompact : QLPreviewViewStyleNormal;
    QLPreviewView *view = [[previewClass alloc] initWithFrame:NSZeroRect style:style];
    if (view == nil) { return nil; }

    // SwiftUI closes the preview during dismantle, including when its window closes.
    view.shouldCloseWithWindow = NO;
    if (compact) { view.autostarts = NO; }
    return view;
}

void PFUpdateQuickLookPreview(NSView *view, NSURL *url) {
    QLPreviewView *preview = (QLPreviewView *)view;
    if (![url isEqual:preview.previewItem]) {
        preview.previewItem = (id<QLPreviewItem>)url;
    }
}

void PFCloseQuickLookPreview(NSView *view) {
    [(QLPreviewView *)view close];
}
