use crate::text_diff::{MAX_FILE_BYTES, MAX_LINE_BYTES};
use objc2::rc::autoreleasepool;
use objc2::AnyThread;
use objc2_foundation::NSData;
use objc2_pdf_kit::PDFDocument;

pub(super) const MAX_PDF_BYTES: usize = 4 * 1024 * 1024;
const MAX_PAGES: usize = 64;

pub(super) struct ExtractedPdf {
    pub pages: Vec<(usize, String)>,
    pub issue: Option<String>,
}

pub(super) fn extract(bytes: &[u8]) -> Result<ExtractedPdf, String> {
    objc2::exception::catch(|| {
        autoreleasepool(|_| {
            let data = NSData::with_bytes(bytes);
            // SAFETY: PDFKit receives immutable local data, and all page indexes are
            // checked against this document's page count. Nothing is rendered.
            let document = unsafe { PDFDocument::initWithData(PDFDocument::alloc(), &data) }
                .ok_or("Could not open PDF.")?;
            if unsafe { document.isLocked() || !document.allowsCopying() } {
                return Err("PDF is locked or its permissions prevent text extraction.".into());
            }
            let page_count = unsafe { document.pageCount() };
            let mut pages = Vec::new();
            let mut remaining = MAX_FILE_BYTES;
            let mut no_text = 0;
            let mut omitted = page_count.saturating_sub(MAX_PAGES);
            for index in 0..page_count.min(MAX_PAGES) {
                autoreleasepool(|_| {
                    let Some(text) = (unsafe {
                        document.pageAtIndex(index).and_then(|page| page.string())
                    }) else {
                        no_text += 1;
                        return;
                    };
                    if text.len_utf16() > remaining {
                        omitted += 1;
                        return;
                    }
                    let text = text.to_string();
                    if text.trim().is_empty() {
                        no_text += 1;
                    } else if text.len() > remaining
                        || text.lines().any(|line| {
                            line.len() > MAX_LINE_BYTES
                                || line.chars().any(|c| c.is_control() && c != '\t')
                        })
                    {
                        omitted += 1;
                    } else {
                        remaining -= text.len();
                        pages.push((index + 1, text));
                    }
                });
            }
            let mut issues = Vec::new();
            if no_text > 0 {
                issues.push(format!(
                    "No extractable text on {no_text} page(s). Scanned pages need OCR."
                ));
            }
            if omitted > 0 {
                issues.push(format!(
                    "{omitted} PDF page(s) exceeded extraction limits or contained unsupported text."
                ));
            }
            if pages.is_empty() {
                return Err(if issues.is_empty() {
                    "PDF contains no pages.".into()
                } else {
                    issues.join(" ")
                });
            }
            Ok(ExtractedPdf {
                pages,
                issue: (!issues.is_empty()).then(|| issues.join(" ")),
            })
        })
    })
    .map_err(|_| "PDFKit could not read the PDF.".to_owned())?
}
