#[derive(Debug, PartialEq, Eq)]
pub enum InputError {
    EmptyFrame,
    InvalidLayout,
}

/// A borrowed, premultiplied sRGB BGRA buffer. Row zero is the top of the image.
#[derive(Clone, Copy, Debug)]
pub struct FrameView<'a> {
    bytes: &'a [u8],
    pub(crate) width: usize,
    pub(crate) height: usize,
    stride: usize,
}

impl<'a> FrameView<'a> {
    pub fn new(
        bytes: &'a [u8],
        width: u32,
        height: u32,
        row_stride: usize,
    ) -> Result<Self, InputError> {
        if width == 0 || height == 0 {
            return Err(InputError::EmptyFrame);
        }
        let (width, height) = (width as usize, height as usize);
        let row_bytes = width.checked_mul(4).ok_or(InputError::InvalidLayout)?;
        let last_end = row_stride
            .checked_mul(height - 1)
            .and_then(|n| n.checked_add(row_bytes));
        if row_stride < row_bytes || last_end.is_none_or(|n| n > bytes.len()) {
            return Err(InputError::InvalidLayout);
        }
        Ok(Self {
            bytes,
            width,
            height,
            stride: row_stride,
        })
    }

    pub(crate) fn pixel(&self, x: usize, y: usize) -> &[u8] {
        let start = self.stride * y + x * 4;
        &self.bytes[start..start + 4]
    }
}
