use ironrdp_pdu::input::{
    fast_path::{FastPathInputEvent as Event, KeyboardFlags as Key},
    mouse::{MousePdu, PointerFlags as Mouse},
};
use ironrdp_session::image::DecodedImage;
use std::sync::Mutex;
use tokio::sync::{Notify, mpsc};

pub struct Desktop {
    pub input: mpsc::Sender<Vec<Event>>,
    pub request: Notify,
    frame: Mutex<Option<(u16, u16, Vec<u8>)>>,
}

impl Desktop {
    pub fn new(input: mpsc::Sender<Vec<Event>>) -> Self {
        Self {
            input,
            request: Notify::new(),
            frame: Mutex::new(None),
        }
    }

    pub fn snapshot(&self, image: &DecodedImage) {
        if let Ok(mut frame) = self.frame.lock() {
            *frame = Some((image.width(), image.height(), image.data().to_vec()));
        }
    }
}

fn current() -> Option<std::sync::Arc<crate::session::SessionHandle>> {
    crate::CURRENT.lock().ok()?.clone()
}

/// Returns width and height packed into the high and low halves, or zero if unchanged.
///
/// # Safety
/// The caller must supply a writable buffer of at least capacity bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn rdpview_frame(dst: *mut u8, capacity: usize) -> u32 {
    let Some(handle) = current() else { return 0 };
    let Some(desktop) = &handle.desktop else {
        return 0;
    };
    desktop.request.notify_one();
    let Some((w, h, pixels)) = desktop.frame.lock().ok().and_then(|mut f| f.take()) else {
        return 0;
    };
    if dst.is_null()
        || pixels.len() > capacity
        || pixels.len() != usize::from(w) * usize::from(h) * 4
    {
        return 0;
    }
    unsafe { std::ptr::copy_nonoverlapping(pixels.as_ptr(), dst, pixels.len()) };
    (u32::from(w) << 16) | u32::from(h)
}

fn send(events: Vec<Event>) -> bool {
    current().is_some_and(|h| {
        h.desktop
            .as_ref()
            .is_some_and(|d| d.input.try_send(events).is_ok())
    })
}

fn click(x: u16, y: u16) -> Vec<Event> {
    [
        Mouse::MOVE,
        Mouse::DOWN | Mouse::LEFT_BUTTON,
        Mouse::LEFT_BUTTON,
    ]
    .map(|flags| {
        Event::MouseEvent(MousePdu {
            flags,
            number_of_wheel_rotation_units: 0,
            x_position: x,
            y_position: y,
        })
    })
    .to_vec()
}

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_click(x: u16, y: u16) {
    send(click(x, y));
}

fn keystroke(code: u8, modifier: u8, extended: bool) -> Vec<Event> {
    let mut events = Vec::new();
    if modifier != 0 {
        events.push(Event::KeyboardEvent(Key::empty(), modifier));
    }
    let flags = if extended {
        Key::EXTENDED
    } else {
        Key::empty()
    };
    events.push(Event::KeyboardEvent(flags, code));
    events.push(Event::KeyboardEvent(flags | Key::RELEASE, code));
    if modifier != 0 {
        events.push(Event::KeyboardEvent(Key::RELEASE, modifier));
    }
    events
}

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_key(code: u8, modifier: u8, extended: u8) {
    send(keystroke(code, modifier, extended != 0));
}

#[unsafe(no_mangle)]
pub extern "C" fn rdpview_text(text: *const std::os::raw::c_char) -> u8 {
    let text = crate::cstr_to_string(text);
    if text.len() > 4096 {
        return 0;
    }
    let events = text
        .encode_utf16()
        .flat_map(|unit| {
            [
                Event::UnicodeKeyboardEvent(Key::empty(), unit),
                Event::UnicodeKeyboardEvent(Key::RELEASE, unit),
            ]
        })
        .collect();
    send(events) as u8
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn desktop_exports_only_new_frames_and_sends_unicode() {
        let (input, mut events) = mpsc::channel(8);
        let handle = crate::session::SessionHandle::new(3190, Some(Desktop::new(input)));
        let image = DecodedImage::new(
            ironrdp_graphics::image_processing::PixelFormat::RgbA32,
            800,
            1100,
        );
        handle.desktop.as_ref().unwrap().snapshot(&image);
        *crate::CURRENT.lock().unwrap() = Some(handle);
        let mut buffer = vec![0u8; 800 * 1100 * 4];
        let mut read = || unsafe { rdpview_frame(buffer.as_mut_ptr(), buffer.len()) };
        assert_eq!(read(), (800 << 16) | 1100);
        assert_eq!(read(), 0);
        assert_eq!(rdpview_text(c"Ø".as_ptr()), 1);
        assert!(
            matches!(events.try_recv().unwrap().as_slice(), [Event::UnicodeKeyboardEvent(_,216), Event::UnicodeKeyboardEvent(k,216)] if *k==Key::RELEASE)
        );
        crate::rdpview_stop();
        assert_eq!(read(), 0);
    }

    #[test]
    fn alt_tab_and_click_leave_no_keys_down() {
        let keys = keystroke(0x0f, 0x38, false);
        assert!(
            matches!(keys.as_slice(), [Event::KeyboardEvent(_,0x38), Event::KeyboardEvent(_,0xf),
            Event::KeyboardEvent(a,0xf), Event::KeyboardEvent(b,0x38)] if *a==Key::RELEASE && *b==Key::RELEASE)
        );
        let tap = click(451, 321);
        assert!(
            matches!(tap.last(),Some(Event::MouseEvent(m)) if m.flags==Mouse::LEFT_BUTTON && m.x_position==451 && m.y_position==321)
        );
    }
}
