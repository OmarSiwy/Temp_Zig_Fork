var zeta: u32 linksection(".repro_zeta") = 50;

pub fn inZeta(x: u32) linksection(".repro_zeta_text") u32 {
    return x + zeta;
}
