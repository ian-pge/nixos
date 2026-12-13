//! Moves and presses a virtual pointer in a Wayland compositor, so that
//! `tests/headless.sh` can draw and click in the headless sway.
//!
//!   pointer WIDTH HEIGHT COMMAND...
//!
//! Commands are `move X Y`, `down`, `up`, `click X Y`, `drag X1 Y1 X2 Y2
//! [X3 Y3...]` and `wait MILLISECONDS`, with positions in pixels of an output
//! of WIDTH × HEIGHT. It speaks the wlr virtual pointer protocol, which
//! sway supports, to the compositor in `$WAYLAND_DISPLAY`.

use std::env;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::PathBuf;
use std::thread::sleep;
use std::time::{Duration, Instant};

const DISPLAY: u32 = 1;
const BUTTON_LEFT: u32 = 0x110;
/// Pixels between the positions sent along a drag.
const DRAG_STEP: f32 = 3.0;

type Error = Box<dyn std::error::Error>;

enum Arg<'a> {
    Uint(u32),
    Str(&'a str),
}

struct Connection {
    stream: UnixStream,
    started: Instant,
    next_id: u32,
    registry: u32,
    extent: (u32, u32),
    pointer: u32,
}

impl Connection {
    fn new_id(&mut self) -> u32 {
        self.next_id += 1;
        self.next_id
    }

    fn send(&mut self, object: u32, opcode: u32, args: &[Arg]) -> Result<(), Error> {
        let mut body = Vec::new();
        for arg in args {
            match arg {
                Arg::Uint(value) => body.extend(value.to_le_bytes()),
                Arg::Str(text) => {
                    body.extend((text.len() as u32 + 1).to_le_bytes());
                    body.extend(text.as_bytes());
                    body.push(0);
                    body.resize(body.len().next_multiple_of(4), 0);
                }
            }
        }
        let size = 8 + body.len() as u32;
        let mut message = Vec::with_capacity(size as usize);
        message.extend(object.to_le_bytes());
        message.extend((size << 16 | opcode).to_le_bytes());
        message.extend(body);
        self.stream.write_all(&message)?;
        Ok(())
    }

    fn read_event(&mut self) -> Result<(u32, u32, Vec<u8>), Error> {
        let mut header = [0; 8];
        self.stream.read_exact(&mut header)?;
        let object = u32::from_le_bytes(header[0..4].try_into()?);
        let word = u32::from_le_bytes(header[4..8].try_into()?);
        let mut body = vec![0; (word >> 16) as usize - 8];
        self.stream.read_exact(&mut body)?;
        Ok((object, word & 0xffff, body))
    }

    /// Waits until the compositor has handled everything sent so far, and
    /// returns the globals it announced meanwhile: name, interface, version.
    fn roundtrip(&mut self) -> Result<Vec<(u32, String, u32)>, Error> {
        let callback = self.new_id();
        self.send(DISPLAY, 0, &[Arg::Uint(callback)])?;
        let mut globals = Vec::new();
        loop {
            let (object, opcode, body) = self.read_event()?;
            if object == callback && opcode == 0 {
                return Ok(globals);
            }
            if object == DISPLAY && opcode == 0 {
                let length = u32::from_le_bytes(body[8..12].try_into()?) as usize;
                let message = String::from_utf8_lossy(&body[12..12 + length - 1]);
                return Err(format!("compositor error: {message}").into());
            }
            if object == self.registry && opcode == 0 {
                let name = u32::from_le_bytes(body[0..4].try_into()?);
                let length = u32::from_le_bytes(body[4..8].try_into()?) as usize;
                let interface = String::from_utf8_lossy(&body[8..8 + length - 1]).into_owned();
                let offset = 8 + length.next_multiple_of(4);
                let version = u32::from_le_bytes(body[offset..offset + 4].try_into()?);
                globals.push((name, interface, version));
            }
        }
    }

    fn time(&self) -> u32 {
        self.started.elapsed().as_millis() as u32
    }

    fn move_to(&mut self, x: f32, y: f32) -> Result<(), Error> {
        let (width, height) = self.extent;
        let time = self.time();
        let x = x.clamp(0.0, width as f32) as u32;
        let y = y.clamp(0.0, height as f32) as u32;
        self.send(
            self.pointer,
            1,
            &[
                Arg::Uint(time),
                Arg::Uint(x),
                Arg::Uint(y),
                Arg::Uint(width),
                Arg::Uint(height),
            ],
        )?;
        self.send(self.pointer, 4, &[])
    }

    fn button(&mut self, pressed: bool) -> Result<(), Error> {
        let time = self.time();
        let state = u32::from(pressed);
        self.send(
            self.pointer,
            2,
            &[Arg::Uint(time), Arg::Uint(BUTTON_LEFT), Arg::Uint(state)],
        )?;
        self.send(self.pointer, 4, &[])
    }
}

fn connect(extent: (u32, u32)) -> Result<Connection, Error> {
    let runtime = env::var_os("XDG_RUNTIME_DIR").ok_or("XDG_RUNTIME_DIR is not set")?;
    let display = env::var_os("WAYLAND_DISPLAY").ok_or("WAYLAND_DISPLAY is not set")?;
    let stream = UnixStream::connect(PathBuf::from(runtime).join(display))?;
    let mut connection = Connection {
        stream,
        started: Instant::now(),
        next_id: DISPLAY,
        registry: 0,
        extent,
        pointer: 0,
    };
    connection.registry = connection.new_id();
    let registry = connection.registry;
    connection.send(DISPLAY, 1, &[Arg::Uint(registry)])?;
    let globals = connection.roundtrip()?;
    let find = |wanted: &str| {
        globals
            .iter()
            .find(|(_, interface, _)| interface == wanted)
            .map(|(name, _, _)| *name)
            .ok_or_else(|| format!("the compositor has no {wanted}"))
    };
    let manager_name = find("zwlr_virtual_pointer_manager_v1")?;
    let seat_name = find("wl_seat")?;

    let manager = connection.new_id();
    let interface = "zwlr_virtual_pointer_manager_v1";
    connection.send(
        registry,
        0,
        &[
            Arg::Uint(manager_name),
            Arg::Str(interface),
            Arg::Uint(1),
            Arg::Uint(manager),
        ],
    )?;
    let seat = connection.new_id();
    connection.send(
        registry,
        0,
        &[
            Arg::Uint(seat_name),
            Arg::Str("wl_seat"),
            Arg::Uint(1),
            Arg::Uint(seat),
        ],
    )?;
    connection.pointer = connection.new_id();
    let pointer = connection.pointer;
    connection.send(manager, 0, &[Arg::Uint(seat), Arg::Uint(pointer)])?;
    connection.roundtrip()?;
    Ok(connection)
}

fn number(args: &mut impl Iterator<Item = String>) -> Result<f32, Error> {
    let arg = args.next().ok_or("missing number")?;
    Ok(arg.parse::<f32>()?)
}

fn run() -> Result<(), Error> {
    let mut args = env::args().skip(1).peekable();
    let width = number(&mut args)? as u32;
    let height = number(&mut args)? as u32;
    let mut connection = connect((width, height))?;
    while let Some(command) = args.next() {
        match command.as_str() {
            "move" => {
                let (x, y) = (number(&mut args)?, number(&mut args)?);
                connection.move_to(x, y)?;
            }
            "down" => connection.button(true)?,
            "up" => connection.button(false)?,
            "click" => {
                let (x, y) = (number(&mut args)?, number(&mut args)?);
                connection.move_to(x, y)?;
                connection.button(true)?;
                connection.button(false)?;
            }
            "drag" => {
                let mut points = Vec::new();
                while args.peek().is_some_and(|next| next.parse::<f32>().is_ok()) {
                    points.push((number(&mut args)?, number(&mut args)?));
                }
                let Some(&first) = points.first() else {
                    return Err("drag needs points".into());
                };
                connection.move_to(first.0, first.1)?;
                connection.roundtrip()?;
                connection.button(true)?;
                let mut position = first;
                for &(x, y) in &points[1..] {
                    let steps = ((x - position.0).hypot(y - position.1) / DRAG_STEP)
                        .ceil()
                        .max(1.0) as usize;
                    for step in 1..=steps {
                        let t = step as f32 / steps as f32;
                        connection.move_to(
                            position.0 + (x - position.0) * t,
                            position.1 + (y - position.1) * t,
                        )?;
                        sleep(Duration::from_millis(4));
                    }
                    position = (x, y);
                }
                connection.button(false)?;
            }
            "wait" => sleep(Duration::from_millis(number(&mut args)? as u64)),
            other => return Err(format!("unknown command {other:?}").into()),
        }
        connection.roundtrip()?;
    }
    connection.roundtrip()?;
    Ok(())
}

fn main() {
    if let Err(error) = run() {
        eprintln!("pointer: {error}");
        std::process::exit(1);
    }
}
