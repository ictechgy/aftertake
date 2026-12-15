//! A radix-2 FFT of a real signal, in float32. Small and plain: the spectrogram is its only user, and one
//! 2048-point transform per column is far from a bottleneck (a four-minute song is 45,000 of them).

use std::f64::consts::PI;

pub(crate) struct Fft {
    n: usize,
    /// bit-reversed index of every position
    rev: Vec<u32>,
    /// e^(-2πik/n) for k < n/2
    cos: Vec<f32>,
    sin: Vec<f32>,
}

impl Fft {
    /// `n` must be a power of two, at least 2.
    pub(crate) fn new(n: usize) -> Fft {
        assert!(n >= 2 && n.is_power_of_two(), "FFT size {n} is not a power of two");
        let bits = n.trailing_zeros();
        let rev = (0..n as u32).map(|i| i.reverse_bits() >> (32 - bits)).collect();
        let (cos, sin) = (0..n / 2)
            .map(|k| {
                let a = -2.0 * PI * k as f64 / n as f64;
                (a.cos() as f32, a.sin() as f32)
            })
            .unzip();
        Fft { n, rev, cos, sin }
    }

    /// Transforms `re` + i·`im` in place (the mathematical DFT, no scaling).
    pub(crate) fn forward(&self, re: &mut [f32], im: &mut [f32]) {
        let n = self.n;
        debug_assert!(re.len() == n && im.len() == n);
        for (i, &rev) in self.rev.iter().enumerate().take(n) {
            let j = rev as usize;
            if i < j {
                re.swap(i, j);
                im.swap(i, j);
            }
        }
        let mut len = 2;
        while len <= n {
            let (half, step) = (len / 2, n / len);
            for start in (0..n).step_by(len) {
                for k in 0..half {
                    let (wr, wi) = (self.cos[k * step], self.sin[k * step]);
                    let (a, b) = (start + k, start + k + half);
                    let tr = re[b] * wr - im[b] * wi;
                    let ti = re[b] * wi + im[b] * wr;
                    re[b] = re[a] - tr;
                    im[b] = im[a] - ti;
                    re[a] += tr;
                    im[a] += ti;
                }
            }
            len *= 2;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dft(x: &[f32]) -> Vec<(f64, f64)> {
        let n = x.len();
        (0..n)
            .map(|k| {
                x.iter().enumerate().fold((0.0, 0.0), |(re, im), (i, v)| {
                    let a = -2.0 * PI * (k * i % n) as f64 / n as f64;
                    (re + f64::from(*v) * a.cos(), im + f64::from(*v) * a.sin())
                })
            })
            .collect()
    }

    #[test]
    fn it_agrees_with_the_definition() {
        for n in [2usize, 4, 8, 64, 256] {
            let x: Vec<f32> = (0..n).map(|i| ((i * 37 + 11) % 23) as f32 / 23.0 - 0.4).collect();
            let (mut re, mut im) = (x.clone(), vec![0.0f32; n]);
            Fft::new(n).forward(&mut re, &mut im);
            for (k, (wr, wi)) in dft(&x).into_iter().enumerate() {
                assert!((f64::from(re[k]) - wr).abs() < 1e-3 && (f64::from(im[k]) - wi).abs() < 1e-3, "n {n} bin {k}");
            }
        }
    }

    #[test]
    fn an_impulse_is_flat_and_a_tone_is_one_bin() {
        let n = 2048;
        let fft = Fft::new(n);
        let (mut re, mut im) = (vec![0.0f32; n], vec![0.0f32; n]);
        re[0] = 1.0;
        fft.forward(&mut re, &mut im);
        assert!(re.iter().all(|v| (v - 1.0).abs() < 1e-6) && im.iter().all(|v| v.abs() < 1e-6));

        let bin = 100;
        let mut re: Vec<f32> = (0..n).map(|i| (2.0 * PI * (bin * i) as f64 / n as f64).cos() as f32).collect();
        let mut im = vec![0.0f32; n];
        fft.forward(&mut re, &mut im);
        for k in 0..n {
            let mag = (re[k] * re[k] + im[k] * im[k]).sqrt();
            let want = if k == bin || k == n - bin { n as f32 / 2.0 } else { 0.0 };
            assert!((mag - want).abs() < 0.01, "bin {k}: {mag}");
        }
    }

    #[test]
    #[should_panic(expected = "not a power of two")]
    fn a_size_that_is_not_a_power_of_two_is_a_bug() {
        Fft::new(1000);
    }
}
