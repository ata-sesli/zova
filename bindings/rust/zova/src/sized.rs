//! Structs of the C ABI that begin with `struct_size` and can gain fields
//! (`include/zova.h`, "Structs that can grow").

/// What a struct passed to the library sets as `struct_size`.
pub(crate) const fn struct_size<T>() -> u32 {
    std::mem::size_of::<T>() as u32
}

/// Copies an element of a list the library allocated: the bytes inside the
/// `struct_size` it set. A field the element does not have is zero.
///
/// # Safety
///
/// `element` points to a live struct that begins with its `u32` size, and
/// all-zero bytes are a valid `T`.
pub(crate) unsafe fn read_element<T: Copy>(element: *const T) -> T {
    let mut copy = std::mem::MaybeUninit::<T>::zeroed();
    // SAFETY: the element is readable for its own size, the copy for T's,
    // and zeros are a valid T.
    unsafe {
        let size = element.cast::<u32>().read() as usize;
        let size = size.min(std::mem::size_of::<T>());
        std::ptr::copy_nonoverlapping(element.cast::<u8>(), copy.as_mut_ptr().cast::<u8>(), size);
        copy.assume_init()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[repr(C)]
    #[derive(Clone, Copy, Debug, PartialEq)]
    struct Element {
        struct_size: u32,
        state: u32,
        added_later: u64,
    }

    #[test]
    fn an_element_is_read_inside_its_own_size() {
        let mut stored = Element {
            struct_size: struct_size::<Element>(),
            state: 3,
            added_later: 9,
        };
        // SAFETY: a live element that begins with its size.
        assert_eq!(unsafe { read_element(&stored) }, stored);
        // From a library without the last field: what follows is not ours.
        stored.struct_size = 8;
        let read = unsafe { read_element(&stored) };
        assert_eq!((read.state, read.added_later), (3, 0));
        // From a library whose element is larger.
        stored.struct_size = 64;
        assert_eq!(unsafe { read_element(&stored) }, stored);
    }
}
