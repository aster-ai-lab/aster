//! Test fixture. Render an actual PTY byte sequence with the TUI suite's
//! vt100 dependency. No transcript, expected answer or ACP client lives here.
use std::io::{self, Read};

fn main() -> io::Result<()> {
    let mut args = std::env::args().skip(1);
    let mut dimension = || {
        args.next()
            .and_then(|v| v.parse::<u16>().ok())
            .filter(|n| (20..=300).contains(n))
            .expect("invalid terminal dimension")
    };
    let (rows, columns) = (dimension(), dimension());
    let mut parser = vt100::Parser::new(rows, columns, 0);
    let mut stream = io::stdin().lock();
    let mut data = [0; 65536];
    loop {
        let count = stream.read(&mut data)?;
        if count == 0 {
            break;
        }
        parser.process(&data[..count]);
    }
    for row in parser.screen().rows(0, columns.saturating_sub(12)) {
        println!("{row}");
    }
    Ok(())
}
