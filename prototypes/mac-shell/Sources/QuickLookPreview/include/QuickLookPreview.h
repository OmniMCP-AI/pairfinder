#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

NSView * _Nullable PFMakeQuickLookPreview(BOOL compact) NS_RETURNS_RETAINED;
void PFUpdateQuickLookPreview(NSView *view, NSURL *url);
void PFCloseQuickLookPreview(NSView *view);

NS_ASSUME_NONNULL_END
