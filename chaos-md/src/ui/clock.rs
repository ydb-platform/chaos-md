use super::*;
use chrono::{DateTime, Timelike};

// Две вертикальные точки на ячейку, три ячейки на цифру.
const DIGITS: [[&str; 3]; 10] = [
    ["█▀█", "█ █", "▀▀▀"],
    ["▄█ ", " █ ", "▀▀▀"],
    ["▀▀█", "█▀▀", "▀▀▀"],
    ["▀▀█", " ▀█", "▀▀▀"],
    ["█ █", "▀▀█", "  ▀"],
    ["█▀▀", "▀▀█", "▀▀▀"],
    ["█▀▀", "█▀█", "▀▀▀"],
    ["▀▀█", "  █", "  ▀"],
    ["█▀█", "█▀█", "▀▀▀"],
    ["█▀█", "▀▀█", "▀▀▀"],
];

pub fn draw(f: &mut Frame, r: Rect, now: DateTime<Local>, double: bool) -> u16 {
    let compact = r.width < 27;
    let format = if compact { "%H:%M" } else { "%H:%M:%S" };
    let time = now.format(format).to_string();
    let height = if double { 5 } else { 3 };
    for y in 0..height {
        let row = if double { y / 2 } else { y };
        let mut pixels = time
            .bytes()
            .map(|b| match b {
                b':' => ["▄", "▄", " "][row],
                _ => DIGITS[(b - b'0') as usize][row],
            })
            .collect::<Vec<_>>()
            .join(" ");
        if double {
            // Каждую половину исходной ячейки разворачиваем в целую строку.
            let half = if y % 2 == 0 { '▀' } else { '▄' };
            pixels = pixels
                .chars()
                .map(|c| if c == '█' || c == half { '█' } else { ' ' })
                .collect();
        }
        if compact {
            if y == height / 2 {
                pixels.push_str(&format!(":{:02}", now.second()))
            } else {
                pixels.push_str("   ")
            }
        }
        line(f, r, y as u16, Line::styled(pixels, fg(ACCENT)).centered());
    }
    height as u16
}
