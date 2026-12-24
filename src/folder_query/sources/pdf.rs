use super::MAX_OCR_PAGES;
use crate::text_diff::{MAX_FILE_BYTES, MAX_LINE_BYTES};
use objc2::rc::autoreleasepool;
use objc2::AnyThread;
use objc2_core_foundation::{CGPoint, CGRect, CGSize};
use objc2_core_graphics::{
    CGBitmapContextCreate, CGBitmapContextCreateImage, CGColorSpace, CGContext, CGPDFBox, CGPDFPage,
};
use objc2_foundation::{NSArray, NSData, NSDictionary};
use objc2_pdf_kit::{PDFDocument, PDFPage};
use objc2_vision::{
    VNImageRequestHandler, VNRecognizeTextRequest, VNRequest, VNRequestTextRecognitionLevel,
};
use std::panic::AssertUnwindSafe;

pub(crate) const MAX_PDF_BYTES: usize = 4 * 1024 * 1024;
const MAX_PAGES: usize = 64;
const MAX_OCR_EDGE_PIXELS: f64 = 1800.0;

pub(crate) struct ExtractedPdf {
    pub pages: Vec<(usize, String, bool)>,
    pub issue: Option<String>,
}

pub(crate) fn extract(
    bytes: &[u8],
    ocr_remaining: &mut Option<usize>,
) -> Result<ExtractedPdf, String> {
    // An exception can consume an OCR attempt. The shared budget remains valid.
    objc2::exception::catch(AssertUnwindSafe(|| {
        autoreleasepool(|_| {
            let data = NSData::with_bytes(bytes);
            // SAFETY: PDFKit receives immutable local data, and all page indexes are
            // checked against this document's page count.
            let document = unsafe { PDFDocument::initWithData(PDFDocument::alloc(), &data) }
                .ok_or("Could not open PDF.")?;
            if unsafe { document.isLocked() || !document.allowsCopying() } {
                return Err("PDF is locked or its permissions prevent text extraction.".into());
            }
            let page_count = unsafe { document.pageCount() };
            let mut pages = Vec::new();
            let mut remaining = MAX_FILE_BYTES;
            let mut no_text = 0;
            let mut ocr_unreadable = 0;
            let mut ocr_limited = 0;
            let mut omitted = page_count.saturating_sub(MAX_PAGES);
            for index in 0..page_count.min(MAX_PAGES) {
                autoreleasepool(|_| {
                    let Some(page) = (unsafe { document.pageAtIndex(index) }) else {
                        omitted += 1;
                        return;
                    };
                    let embedded = unsafe { page.string() };
                    if embedded.as_ref().is_some_and(|text| text.len_utf16() > remaining) {
                        omitted += 1;
                        return;
                    }
                    let mut text = embedded.map(|text| text.to_string()).unwrap_or_default();
                    let ocr = text.trim().is_empty();
                    if ocr {
                        let Some(budget) = ocr_remaining.as_mut() else {
                            no_text += 1;
                            return;
                        };
                        if *budget == 0 {
                            ocr_limited += 1;
                            return;
                        }
                        *budget -= 1;
                        let recognized = objc2::exception::catch(AssertUnwindSafe(|| recognize(&page, remaining)))
                            .ok()
                            .flatten();
                        let Some(recognized) = recognized else {
                            ocr_unreadable += 1;
                            return;
                        };
                        text = recognized;
                    }
                    if text.len() > remaining
                        || text.lines().any(|line| {
                            line.len() > MAX_LINE_BYTES
                                || line.chars().any(|c| c.is_control() && c != '\t')
                        })
                    {
                        omitted += 1;
                    } else {
                        remaining -= text.len();
                        pages.push((index + 1, text, ocr));
                    }
                });
            }
            let mut issues = Vec::new();
            if no_text > 0 {
                issues.push(format!(
                    "No extractable text on {no_text} page(s). Enable OCR to check scanned pages."
                ));
            }
            if ocr_unreadable > 0 {
                issues.push(format!(
                    "Local OCR returned no usable text on {ocr_unreadable} page(s)."
                ));
            }
            if ocr_limited > 0 {
                issues.push(format!(
                    "Skipped OCR on {ocr_limited} page(s) after reaching the {MAX_OCR_PAGES}-page OCR limit per question."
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
    }))
    .map_err(|_| "PDFKit could not read the PDF.".to_owned())?
}

fn recognize(page: &PDFPage, text_budget: usize) -> Option<String> {
    // SAFETY: The page and document stay alive through rendering and the
    // immutable image stays alive until the synchronous Vision request completes.
    let page = unsafe { page.pageRef() }?;
    let page = Some(&*page);
    let crop_box = CGPDFPage::box_rect(page, CGPDFBox::CropBox);
    let CGSize { width, height } = crop_box.size;
    if ![width, height, crop_box.origin.x, crop_box.origin.y]
        .into_iter()
        .all(f64::is_finite)
        || width <= 0.0
        || height <= 0.0
    {
        return None;
    }
    let edge = width.max(height);
    let mut width = (width / edge * MAX_OCR_EDGE_PIXELS).ceil().max(1.0) as usize;
    let mut height = (height / edge * MAX_OCR_EDGE_PIXELS).ceil().max(1.0) as usize;
    if CGPDFPage::rotation_angle(page).rem_euclid(180) == 90 {
        std::mem::swap(&mut width, &mut height);
    }
    let pixels = CGRect::new(CGPoint::ZERO, CGSize::new(width as f64, height as f64));
    let gray = CGColorSpace::new_device_gray()?;
    // SAFETY: Core Graphics allocates and owns the bitmap because data is null.
    let bitmap = unsafe {
        CGBitmapContextCreate(std::ptr::null_mut(), width, height, 8, 0, Some(&gray), 0)
    }?;
    let context = Some(&*bitmap);
    CGContext::set_gray_fill_color(context, 1.0, 1.0);
    CGContext::fill_rect(context, pixels);
    CGContext::concat_ctm(
        context,
        CGPDFPage::drawing_transform(page, CGPDFBox::CropBox, pixels, 0, true),
    );
    CGContext::draw_pdf_page(context, page);
    let image = CGBitmapContextCreateImage(context)?;

    let request = VNRecognizeTextRequest::new();
    request.setRecognitionLevel(VNRequestTextRecognitionLevel::Fast);
    request.setUsesLanguageCorrection(false);
    // SAFETY: The options dictionary is empty and therefore contains no values
    // with incorrect types.
    let handler = unsafe {
        VNImageRequestHandler::initWithCGImage_options(
            VNImageRequestHandler::alloc(),
            &image,
            &NSDictionary::new(),
        )
    };
    let vision_request: &VNRequest = &request;
    handler
        .performRequests_error(&NSArray::from_slice(&[vision_request]))
        .ok()?;
    let mut text = String::new();
    let observations = request.results()?;
    for index in 0..observations.count() {
        let observation = observations.objectAtIndex(index);
        let candidate = observation.topCandidates(1).firstObject()?;
        let line = candidate.string();
        if line.len_utf16() > MAX_LINE_BYTES {
            return None;
        }
        let line = line.to_string();
        let line = line.trim();
        if line.is_empty() {
            continue;
        }
        if text.len() + line.len() + 1 > text_budget {
            return None;
        }
        text.push_str(line);
        text.push('\n');
    }
    (!text.is_empty()).then_some(text)
}
