use ratatui::style::{Color, Modifier, Style};
pub const BG: Color = Color::Rgb(11, 21, 36);
pub const PANEL: Color = Color::Rgb(18, 37, 57);
pub const BAR: Color = Color::Rgb(32, 53, 75);
pub const TEXT: Color = Color::Rgb(224, 234, 244);
pub const DIM: Color = Color::Rgb(145, 169, 193);
pub const BORDER: Color = Color::Rgb(69, 94, 118);
pub const FOCUS: Color = Color::Rgb(19, 84, 113);
pub const ACCENT: Color = Color::Rgb(102, 235, 228);
pub const OK: Color = Color::Rgb(131, 239, 178);
pub const ERR: Color = Color::Rgb(255, 137, 149);
pub const WARN: Color = Color::Rgb(255, 209, 120);
pub fn fg(c: Color) -> Style {
    Style::default().fg(c)
}
pub fn bold(c: Color) -> Style {
    fg(c).add_modifier(Modifier::BOLD)
}
