var alpha: u32 linksection(".repro_alpha") = 10;

pub fn inAlpha(x: u32) linksection(".repro_alpha_text") u32 {
    return x + alpha;
}
