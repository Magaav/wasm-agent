//! Read only on an explicit paste. Copy one format while the clipboard is open;
//! release the system-wide lock before decoding or compressing anything.
use super::{clipboard_image, clipboard_text, Clipboard, CLIPBOARD_MAX};
use image::{codecs::bmp::BmpDecoder, codecs::png::PngEncoder, ImageDecoder, ImageEncoder};
use std::io::Cursor;

// A 4K screen is ~32 MiB *before* PNG compression. Limit both the native
// allocation we copy and the decoded bitmap, separately from the upload cap.
const BITMAP_MAX: usize = 64 * 1024 * 1024;
const LARGE_IMAGE: &str = "the clipboard image is over 20 MB";
const LARGE_TEXT: &str = "the clipboard text is over 20 MB";
const LARGE_BITMAP: &str = "the clipboard bitmap is too large; copy a smaller region";

#[derive(Clone, Copy)]
enum Format {
    Png,
    Dib,
    Unicode,
}

impl Format {
    fn check_size(self, size: usize) -> Result<(), String> {
        match self {
            Self::Png if size > CLIPBOARD_MAX => Err(LARGE_IMAGE.into()),
            Self::Dib if size > BITMAP_MAX => Err(LARGE_BITMAP.into()),
            Self::Unicode if size > 2 * CLIPBOARD_MAX + 2 => Err(LARGE_TEXT.into()),
            _ => Ok(()),
        }
    }

    fn decode(self, mut bytes: Vec<u8>) -> Result<Clipboard, String> {
        match self {
            Self::Unicode => {
                // CF_UNICODETEXT ends at the first NUL, not GlobalSize. Never
                // paste allocator padding or data after the terminator.
                let mut words = bytes
                    .chunks_exact(2)
                    .map(|b| u16::from_le_bytes([b[0], b[1]]));
                let end = words
                    .position(|w| w == 0)
                    .ok_or("unterminated Windows clipboard text")?;
                let mut text = String::new();
                for ch in char::decode_utf16(
                    bytes[..2 * end]
                        .chunks_exact(2)
                        .map(|b| u16::from_le_bytes([b[0], b[1]])),
                ) {
                    text.push(ch.unwrap_or(char::REPLACEMENT_CHARACTER));
                    if text.len() > CLIPBOARD_MAX {
                        return Err(LARGE_TEXT.into());
                    }
                }
                clipboard_text(text.into_bytes())
            }
            Self::Png => {
                // A registered PNG is already encoded. Do not send trailing
                // bytes from the backing allocation along with the image.
                let end = png_end(&bytes).ok_or("invalid Windows clipboard PNG")?;
                bytes.truncate(end);
                clipboard_image(bytes)
            }
            Self::Dib => {
                let decoder = BmpDecoder::new_without_file_header(Cursor::new(bytes))
                    .map_err(|_| "invalid Windows clipboard bitmap")?;
                if decoder.total_bytes() > BITMAP_MAX as u64 {
                    return Err(LARGE_BITMAP.into());
                }
                let (width, height) = decoder.dimensions();
                let color = decoder.color_type();
                let mut pixels = vec![0; decoder.total_bytes() as usize];
                decoder
                    .read_image(&mut pixels)
                    .map_err(|_| "incomplete Windows clipboard bitmap")?;
                let mut png = Vec::new();
                PngEncoder::new(&mut png)
                    .write_image(&pixels, width, height, color.into())
                    .map_err(|_| "could not encode the clipboard bitmap")?;
                if png.len() > CLIPBOARD_MAX {
                    return Err(LARGE_IMAGE.into());
                }
                clipboard_image(png)
            }
        }
    }
}

fn png_end(bytes: &[u8]) -> Option<usize> {
    let mut rest = bytes.strip_prefix(b"\x89PNG\r\n\x1a\n")?;
    if rest.get(4..8)? != b"IHDR" {
        return None;
    }
    loop {
        let size = u32::from_be_bytes(rest.get(..4)?.try_into().ok()?) as usize;
        let kind = rest.get(4..8)?;
        rest = rest.get(size.checked_add(12)?..)?; // length, type, data, CRC
        if kind == b"IEND" && size == 0 {
            return Some(bytes.len() - rest.len());
        }
    }
}

#[cfg(windows)]
pub(super) fn read(off: bool) -> Result<Clipboard, String> {
    if off {
        return Err("clipboard reading is off here (WA_CLIPBOARD=off)".into());
    }
    let (format, bytes) = native::snapshot()?;
    format.decode(bytes)
}

#[cfg(windows)]
mod native {
    use super::Format;
    use windows_sys::Win32::System::{
        DataExchange::{
            CloseClipboard, CountClipboardFormats, GetClipboardData, IsClipboardFormatAvailable,
            OpenClipboard, RegisterClipboardFormatW,
        },
        Memory::{GlobalLock, GlobalSize, GlobalUnlock},
        Ole::{CF_DIB, CF_DIBV5, CF_UNICODETEXT},
    };

    struct Open;
    impl Drop for Open {
        fn drop(&mut self) {
            unsafe {
                CloseClipboard();
            }
        }
    }

    pub(super) fn snapshot() -> Result<(Format, Vec<u8>), String> {
        // A snipping tool may still have it open when the user presses paste.
        let mut attempts = 0;
        while unsafe { OpenClipboard(std::ptr::null_mut()) } == 0 {
            if attempts == 4 {
                return Err("Windows clipboard unavailable; try pasting again".into());
            }
            attempts += 1;
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        let _open = Open;
        let formats = [
            (
                unsafe { RegisterClipboardFormatW(windows_sys::w!("PNG")) },
                Format::Png,
            ),
            (
                unsafe { RegisterClipboardFormatW(windows_sys::w!("image/png")) },
                Format::Png,
            ),
            (CF_DIB as u32, Format::Dib),
            (CF_DIBV5 as u32, Format::Dib),
            (CF_UNICODETEXT as u32, Format::Unicode),
        ];
        for (id, format) in formats {
            if id == 0 || unsafe { IsClipboardFormatAvailable(id) } == 0 {
                continue;
            }
            // All formats above use clipboard-owned HGLOBALs. Never free them
            // or let a reference escape the lock. Check the size before copy.
            unsafe {
                let handle = GetClipboardData(id);
                if handle.is_null() {
                    return Err("could not read the Windows clipboard".into());
                }
                let len = GlobalSize(handle);
                if len == 0 {
                    return Err("the clipboard is empty".into());
                }
                format.check_size(len)?;
                let data = GlobalLock(handle);
                if data.is_null() {
                    return Err("could not lock the clipboard data".into());
                }
                let bytes = std::slice::from_raw_parts(data.cast::<u8>(), len).to_vec();
                GlobalUnlock(handle);
                return Ok((format, bytes));
            }
        }
        if unsafe { CountClipboardFormats() } == 0 {
            Err("the clipboard is empty".into())
        } else {
            Err("the clipboard holds neither an image nor text".into())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn unicode_preserves_multiline_drafts_and_stops_at_nul() {
        let data = "α🪟\r\n\t🦀\x1b\0private"
            .encode_utf16()
            .flat_map(u16::to_le_bytes)
            .collect();
        assert_eq!(
            Format::Unicode.decode(data),
            Ok(Clipboard::Text("α🪟\n\t🦀".into()))
        );
        assert!(Format::Unicode.decode(vec![b'x', 0, 0]).is_err());
        assert!(Format::Unicode.decode(vec![0, 0]).is_err());
    }

    fn dib(width: i32, height: i32) -> Vec<u8> {
        let mut header = vec![0; 40];
        header[..4].copy_from_slice(&40u32.to_le_bytes());
        header[4..8].copy_from_slice(&width.to_le_bytes());
        header[8..12].copy_from_slice(&height.to_le_bytes());
        header[12] = 1;
        header[14] = 24;
        header
    }

    #[test]
    fn bottom_up_bgr_rows_with_padding_become_an_upright_png() {
        let mut bitmap = dib(1, 2);
        bitmap.extend([255, 0, 0, 0, 0, 0, 255, 0]);
        let Clipboard::Image(mime, bytes) = Format::Dib.decode(bitmap).unwrap() else {
            panic!()
        };
        assert_eq!(mime, "image/png");
        let rgb = image::load_from_memory(&bytes).unwrap().into_rgb8();
        assert_eq!(rgb.dimensions(), (1, 2));
        assert_eq!(rgb.as_raw(), &[255, 0, 0, 0, 0, 255]);
        let mut padded = bytes.clone();
        padded.extend(b"not part of the screenshot");
        assert_eq!(
            Format::Png.decode(padded),
            Ok(Clipboard::Image(mime, bytes))
        );
    }

    #[test]
    fn top_down_32bit_screenshot_ignores_the_reserved_byte() {
        let mut bitmap = dib(1, -2);
        bitmap[14] = 32;
        bitmap.extend([0, 0, 255, 0, 255, 0, 0, 0]);
        let Clipboard::Image(_, bytes) = Format::Dib.decode(bitmap).unwrap() else {
            panic!()
        };
        let rgba = image::load_from_memory(&bytes).unwrap().into_rgba8();
        assert_eq!(rgba.as_raw(), &[255, 0, 0, 255, 0, 0, 255, 255]);
    }

    #[test]
    fn oversized_and_incomplete_payloads_are_rejected() {
        assert!(Format::Unicode.check_size(2 * CLIPBOARD_MAX + 3).is_err());
        assert!(Format::Png.check_size(CLIPBOARD_MAX + 1).is_err());
        assert!(Format::Dib.check_size(3840 * 2160 * 4).is_ok());
        assert!(Format::Dib.check_size(BITMAP_MAX + 1).is_err());
        assert_eq!(
            Format::Dib.decode(dib(8000, 8000)).unwrap_err(),
            LARGE_BITMAP
        );
        assert!(Format::Dib.decode(dib(1, 1)).is_err());
        assert!(Format::Png
            .decode(b"\x89PNG\r\n\x1a\n\xff\xff\xff\xffIHDR".to_vec())
            .is_err());
    }
}
