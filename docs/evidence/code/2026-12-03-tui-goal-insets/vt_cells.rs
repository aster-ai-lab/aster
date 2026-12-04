//! Decode frames from the evidence runner with ACP's existing vt100 dev dependency.

use std::io::{self, BufRead, Read, Write};

fn number<T: std::str::FromStr>(arg: &str) -> io::Result<T> {
    arg.parse()
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidInput, "invalid frame argument"))
}

fn main() -> io::Result<()> {
    let mut parser = vt100::Parser::new(40, 140, 0);
    let mut input = io::stdin().lock();
    let mut output = io::stdout().lock();
    let mut command = String::new();
    while input.read_line(&mut command)? != 0 {
        let fields: Vec<_> = command.split_whitespace().collect();
        match fields.as_slice() {
            ["data", len] => {
                let len = number::<usize>(len)?;
                if len > 65536 {
                    return Err(io::Error::new(
                        io::ErrorKind::InvalidInput,
                        "oversized frame",
                    ));
                }
                let mut bytes = vec![0; len];
                input.read_exact(&mut bytes)?;
                parser.process(&bytes);
            }
            ["resize", rows, cols] => parser.set_size(number(rows)?, number(cols)?),

            ["cell", row, col] => {
                let cell = parser.screen().cell(number(row)?, number(col)?).expect("cell in bounds");
                writeln!(output, "{:?} {:?}", cell.bgcolor(), cell.contents())?;
                output.flush()?;
            }
            ["screen"] => {
                let screen = parser.screen();
                let (row, col) = screen.cursor_position();
                writeln!(output, "{} {}", row + 1, col + 1)?;
                for line in screen.rows(0, screen.size().1) {
                    writeln!(output, "{}", line.trim_end())?;
                }
                output.flush()?;
            }
            _ => return Err(io::ErrorKind::InvalidInput.into()),
        }
        command.clear();
    }
    Ok(())
}
