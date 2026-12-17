/// Writes little-endian signed PCM and returns the sum of squared samples.
///
/// # Safety
/// For nonzero `count`, the buffers must be aligned and non-overlapping.
/// `input` must be readable for `count` initialized floats and `output`
/// exclusively writable for `count` i16s. Both may be null for zero frames.
#[no_mangle]
pub unsafe extern "C" fn cloudy_pcm(input: *const f32, output: *mut i16, count: usize) -> f64 {
    let mut energy = 0.0_f64;
    for i in 0..count {
        let sample = unsafe { input.add(i).read() };
        let value = if sample.is_finite() {
            sample.clamp(-1.0, 1.0)
        } else {
            0.0
        };
        let pcm = (value * 32767.0_f32) as i16;
        unsafe { output.add(i).write(pcm.to_le()) };
        energy += f64::from(value * value);
    }
    energy
}

#[cfg(test)]
mod tests {
    use super::cloudy_pcm;

    #[test]
    fn empty_input_touches_neither_pointer() {
        let energy = unsafe { cloudy_pcm(std::ptr::null(), std::ptr::null_mut(), 0) };
        assert_eq!(energy, 0.0);
    }

    #[test]
    fn clamps_finite_samples_and_silences_nonfinite_samples() {
        let input = [f32::NAN, f32::INFINITY, f32::NEG_INFINITY, -2.0, 2.0, -0.0];
        let mut output = [1_i16; 6];
        let energy = unsafe { cloudy_pcm(input.as_ptr(), output.as_mut_ptr(), input.len()) };
        assert_eq!(output.map(i16::from_le), [0, 0, 0, -32767, 32767, 0]);
        assert_eq!(energy, 2.0);
    }

    #[test]
    fn truncates_toward_zero_and_writes_little_endian() {
        let input = [-1.0, -0.5, 0.5, 1.0];
        let mut output = [0_i16; 4];
        let energy = unsafe { cloudy_pcm(input.as_ptr(), output.as_mut_ptr(), input.len()) };
        assert_eq!(
            output.map(i16::to_ne_bytes),
            [[0x01, 0x80], [0x01, 0xc0], [0xff, 0x3f], [0xff, 0x7f]]
        );
        assert_eq!(energy, 2.5);
    }

    #[test]
    fn scales_and_squares_in_f32_then_accumulates_in_f64() {
        // The first product rounds up to 16384 in f32 before truncation.
        let x = 0.5_f32 + 1.0 / 65536.0;
        let input = [x, 0.1_f32];
        let mut output = [0_i16; 2];
        let energy = unsafe { cloudy_pcm(input.as_ptr(), output.as_mut_ptr(), input.len()) };
        assert_eq!(output.map(i16::from_le), [16384, 3276]);
        assert_eq!(energy, f64::from(x * x) + f64::from(0.1_f32 * 0.1_f32));
    }
}
