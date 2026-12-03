//! Command signatures: immutable record layouts and their Windows equivalents.
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use crate::object::{
    self, COMMAND_SIGNATURE, E_INVALIDARG, HRESULT, Iid, Object, Table, This, guid,
};
use crate::resource::PAGEABLE_IIDS;

const SIGNATURE_IIDS: [Iid; 4] = [
    guid(
        0xc36a797c,
        0xec80,
        0x4f0a,
        [0x89, 0x85, 0xa7, 0xb2, 0x47, 0x50, 0x82, 0xd1],
    ),
    PAGEABLE_IIDS[0],
    PAGEABLE_IIDS[1],
    PAGEABLE_IIDS[2],
];

#[repr(C)]
pub(crate) struct Desc {
    stride: u32,
    count: u32,
    /// Each a type and up to three 32-bit fields.
    arguments: *const [u32; 4],
    nodes: u32,
}

#[repr(C)]
struct Signature {
    object: Object,
    stride: u32,
    arguments: Arguments,
    #[cfg(windows)]
    native: Option<NativeLayout>,
}

enum Arguments {
    Empty,
    Single([u32; 4]),
    Multiple(Box<[[u32; 4]]>),
}

impl Arguments {
    fn as_slice(&self) -> &[[u32; 4]] {
        match self {
            Self::Empty => &[],
            Self::Single(argument) => std::slice::from_ref(argument),
            Self::Multiple(arguments) => arguments,
        }
    }
}

#[cfg(windows)]
struct NativeLayout {
    kind: u32,
    windows: std::sync::OnceLock<&'static crate::draw::NativeIndirectSignature>,
    padded: Option<std::sync::Arc<crate::draw::NativeIndirectSignature>>,
}

#[cfg(windows)]
impl NativeLayout {
    fn new(arguments: &[[u32; 4]], stride: u32) -> Option<Self> {
        let [[kind, ..]] = arguments else { return None };
        let kind = execution_kind(*kind);
        crate::indirect::ClampLayout::new(kind, stride)?;
        Some(Self { kind, windows: std::sync::OnceLock::new(), padded: None })
    }

    fn prepare(&self, stride: u32) -> Option<&'static crate::draw::NativeIndirectSignature> {
        if let Some(&prepared) = self.windows.get() {
            return Some(prepared);
        }
        let prepared = crate::draw::native_signature(self.kind, stride)?;
        let _ = self.windows.set(prepared);
        Some(prepared)
    }

    fn cached(&self) -> Option<crate::draw::NativeSignature> {
        self.windows.get().map(|&signature| crate::draw::NativeSignature::Common(signature))
            .or_else(|| self.padded.as_ref().map(|signature| crate::draw::NativeSignature::Padded(signature.clone())))
    }
}

/// Device method.
pub(crate) extern "system" fn create(
    _: This,
    desc: *const Desc,
    _root: This,
    iid: *const Iid,
    out: *mut This,
) -> HRESULT {
    // SAFETY: the title passes a description (null is tolerated).
    let Some(desc) = (unsafe { desc.as_ref() }) else {
        return E_INVALIDARG;
    };
    if desc.arguments.is_null() && desc.count > 0 {
        return E_INVALIDARG;
    }
    let arguments = if desc.count == 0 {
        &[][..]
    } else {
        // SAFETY: the title passes `count` argument descriptions.
        unsafe { std::slice::from_raw_parts(desc.arguments, desc.count as usize) }
    };
    tracing::debug!(stride = desc.stride, ?arguments, "command signature");
    #[cfg(windows)]
    let mut native = NativeLayout::new(arguments, desc.stride);
    #[cfg(windows)]
    if crate::indirect::prepare_enabled() && let Some(native) = &mut native {
        if crate::draw::padded_stride(desc.stride) {
            native.padded = crate::draw::padded_signature(native.kind, desc.stride);
        } else {
            let _ = native.prepare(desc.stride);
        }
    }
    let arguments = match arguments {
        [] => Arguments::Empty,
        [argument] => Arguments::Single(*argument),
        arguments => Arguments::Multiple(arguments.into()),
    };
    let signature = Box::new(Signature {
        object: Object::new(&FUNCTIONS),
        stride: desc.stride,
        arguments,
        #[cfg(windows)]
        native,
    });
    object::hand_out(COMMAND_SIGNATURE, signature, iid, &SIGNATURE_IIDS, out)
}

/// A signature's record stride and arguments (type, then up to three
/// fields each).
pub(crate) fn layout<'a>(this: This) -> Option<(u32, &'a [[u32; 4]])> {
    if this.is_null() {
        return None;
    }
    // SAFETY: the title passes one of our signatures.
    let s = unsafe { &*this.cast::<Signature>() };
    Some((s.stride, s.arguments.as_slice()))
}

#[cfg(windows)]
pub(crate) fn native_graphics_layout(this: This) -> Option<(u32, u32)> {
    // SAFETY: the caller passes one of our signatures or null.
    let s = unsafe { this.cast::<Signature>().as_ref()? };
    let layout = s.native.as_ref()?;
    (layout.kind != 2).then_some((layout.kind, s.stride))
}

#[cfg(windows)]
pub(crate) fn cached_native(this: This) -> Option<crate::draw::NativeSignature> {
    // SAFETY: the caller passes one of our signatures or null.
    let s = unsafe { this.cast::<Signature>().as_ref()? };
    s.native.as_ref()?.cached()
}

/// Lowers a verified single-record graphics signature once. Windows
/// signatures are shared by layout and outlive queued commands.
#[cfg(windows)]
pub(crate) fn graphics(this: This) -> Option<crate::draw::NativeSignature> {
    prepared(this, false)
}

/// Windows uses a normal dispatch signature for the title's 105 as well.
pub(crate) fn execution_kind(kind: u32) -> u32 {
    if kind == 105 { 2 } else { kind }
}

#[cfg(windows)]
pub(crate) fn single_record(this: This) -> Option<crate::draw::NativeSignature> {
    prepared(this, true)
}

#[cfg(windows)]
fn prepared(this: This, compute: bool) -> Option<crate::draw::NativeSignature> {
    // SAFETY: the title passes one of our signatures.
    let s = unsafe { this.cast::<Signature>().as_ref()? };
    let layout = s.native.as_ref()?;
    if !compute && layout.kind == 2 { return None; }
    layout.cached().or_else(|| layout.prepare(s.stride).map(crate::draw::NativeSignature::Common))
}

extern "system" fn query(this: This, iid: *const Iid, out: *mut This) -> HRESULT {
    let found = object::is(iid, &SIGNATURE_IIDS).then_some(this);
    object::answer(COMMAND_SIGNATURE, iid, found, out)
}
extern "system" fn release(this: This) -> u32 {
    object::release_boxed::<Signature>(this)
}

/// IUnknown 3, object 4, device child 1.
static FUNCTIONS: Table<24> = {
    let mut f = object::d3d12_object(object::missing_table::<COMMAND_SIGNATURE, 24>());
    f[0] = query as *const ();
    f[2] = release as *const ();
    f[7] = object::parent_device as *const (); // 0x38
    Table(f)
};

#[cfg(test)]
mod tests {
    use super::*;
    use crate::object::{E_NOINTERFACE, E_POINTER, S_FALSE, S_OK, slot};

    #[cfg(windows)]
    #[test]
    fn prepared_graphics_signature_outlives_the_title_object() {
        let null = std::ptr::null();
        let arguments = [[1, 0, 0, 0]];
        let desc = Desc { stride: 20, count: 1, arguments: arguments.as_ptr(), nodes: 0 };
        if crate::host::host().is_none() {
            return;
        }
        let mut title = null;
        assert_eq!(create(null, &desc, null, &SIGNATURE_IIDS[0], &mut title), S_OK);
        let prepared = graphics(title).expect("Windows indexed draw signature");
        assert_eq!(native_graphics_layout(title), Some((1, 20)));
        assert!(std::ptr::eq(&*prepared, &*cached_native(title).unwrap()));
        assert!(std::ptr::eq(&*prepared, &*graphics(title).unwrap()));
        assert_eq!(release(title), 0);
        assert_eq!((prepared.layout.kind, prepared.layout.stride), (1, 20));
        assert!(std::ptr::eq(&*prepared, crate::draw::native_signature(1, 20).unwrap()));
    }

    #[cfg(windows)]
    #[test]
    fn prepared_single_record_accepts_only_supported_layouts() {
        let null = std::ptr::null();
        let make = |arguments: &[[u32; 4]], stride| {
            let desc = Desc { stride, count: arguments.len() as u32, arguments: arguments.as_ptr(), nodes: 0 };
            let mut title = null;
            assert_eq!(create(null, &desc, null, &SIGNATURE_IIDS[0], &mut title), S_OK);
            title
        };
        for (arguments, stride) in [
            (&[[2, 0, 0, 0], [1, 0, 0, 0]][..], 32),
            (&[[105, 0, 0, 0]][..], 8),
            (&[[2, 0, 0, 0]][..], 13),
            (&[[5, 0, 0, 0]][..], 16),
        ] {
            let title = make(arguments, stride);
            assert!(single_record(title).is_none());
            assert_eq!(release(title), 0);
        }
        if crate::host::host().is_none() {
            return;
        }
        let title = make(&[[105, 0, 0, 0]], 12);
        let prepared = single_record(title).expect("Windows dispatch signature");
        assert!(native_graphics_layout(title).is_none());
        assert_eq!((prepared.layout.kind, prepared.layout.stride), (2, 12));
        assert!(std::ptr::eq(&*prepared, &*single_record(title).unwrap()));
        assert!(graphics(title).is_none());
        assert_eq!(release(title), 0);
        assert!(std::ptr::eq(&*prepared, crate::draw::native_signature(2, 12).unwrap()));
    }

    #[test]
    fn null_or_argument_free_descriptions_are_rejected() {
        let null = std::ptr::null();
        let mut signature = null;
        // No description at all.
        assert_eq!(
            create(
                null,
                std::ptr::null(),
                null,
                &SIGNATURE_IIDS[0],
                &mut signature
            ),
            E_INVALIDARG
        );
        assert!(signature.is_null());
        // A count of arguments with nothing behind the pointer.
        let argumentless = Desc {
            stride: 16,
            count: 3,
            arguments: std::ptr::null(),
            nodes: 0,
        };
        assert_eq!(
            create(
                null,
                &argumentless,
                null,
                &SIGNATURE_IIDS[0],
                &mut signature
            ),
            E_INVALIDARG
        );
        assert!(signature.is_null());
    }

    #[test]
    fn signatures_without_arguments_stay_empty() {
        let null = std::ptr::null();
        // Zero arguments and no pointer is a valid, if useless, signature.
        let empty = Desc {
            stride: 16,
            count: 0,
            arguments: std::ptr::null(),
            nodes: 0,
        };
        let mut signature = null;
        assert_eq!(
            create(null, &empty, null, &SIGNATURE_IIDS[0], &mut signature),
            S_OK
        );
        let (stride, arguments) = layout(signature).expect("one of our signatures");
        assert_eq!(stride, 16);
        assert!(arguments.is_empty());
        assert_eq!(
            slot::<extern "system" fn(This) -> u32>(signature, 0x10)(signature),
            0
        );
        // The argument pointer is not read when the count is zero.
        let none: [[u32; 4]; 0] = [];
        let unread = Desc {
            stride: 16,
            count: 0,
            arguments: none.as_ptr(),
            nodes: 0,
        };
        let mut signature = null;
        assert_eq!(
            create(null, &unread, null, &SIGNATURE_IIDS[1], &mut signature),
            S_OK
        );
        let (_, arguments) = layout(signature).expect("one of our signatures");
        assert!(arguments.is_empty());
        assert_eq!(
            slot::<extern "system" fn(This) -> u32>(signature, 0x10)(signature),
            0
        );
    }

    #[test]
    fn arguments_are_copied_out_of_title_memory() {
        // A title reuses the memory its description lived in, while
        // ExecuteIndirect reads the layout long after creation.
        assert!(
            layout(std::ptr::null()).is_none(),
            "no signature, no layout"
        );
        let draw = [0u32, 3, 1, 0]; // three vertices, one instance
        let dispatch = [2u32, 4, 1, 1]; // dispatch 4x1x1 groups
        let expected = [draw, dispatch];
        let mut title_memory = expected;
        let desc = Desc {
            stride: 20,
            count: 2,
            arguments: title_memory.as_ptr(),
            nodes: 0,
        };
        let null = std::ptr::null();
        let mut signature = null;
        assert_eq!(
            create(null, &desc, null, &SIGNATURE_IIDS[0], &mut signature),
            S_OK
        );
        title_memory.fill([9, 9, 9, 9]);
        let (stride, arguments) = layout(signature).expect("one of our signatures");
        assert_eq!(stride, 20);
        assert_eq!(arguments, &expected[..]);
        assert_eq!(
            slot::<extern "system" fn(This) -> u32>(signature, 0x10)(signature),
            0
        );
    }

    #[test]
    fn signatures_answer_their_interfaces_and_count_references() {
        let arguments = [[2u32, 4, 1, 1]]; // dispatch 4x1x1 groups
        let desc = Desc {
            stride: 12,
            count: 1,
            arguments: arguments.as_ptr(),
            nodes: 0,
        };
        let null = std::ptr::null();
        let mut signature = null;
        assert_eq!(
            create(null, &desc, null, &SIGNATURE_IIDS[0], &mut signature),
            S_OK
        );
        assert!(!signature.is_null());
        let query =
            slot::<extern "system" fn(This, *const Iid, *mut This) -> HRESULT>(signature, 0x0);
        // Every interface the signature answers to hands out the same object.
        for iid in &SIGNATURE_IIDS {
            let mut out = null;
            assert_eq!(query(signature, iid, &mut out), S_OK);
            assert_eq!(out as usize, signature as usize);
        }
        // An unknown interface writes null behind and reports it missing.
        let unknown = [0u8; 16];
        let mut out = signature;
        assert_eq!(query(signature, &unknown, &mut out), E_NOINTERFACE);
        assert!(out.is_null());
        // A null interface id is tolerated rather than matched.
        let mut out = signature;
        assert_eq!(query(signature, std::ptr::null(), &mut out), E_NOINTERFACE);
        assert!(out.is_null());
        // No room for the answer is a pointer error.
        assert_eq!(query(signature, &unknown, std::ptr::null_mut()), E_POINTER);
        // References: one from creation, four from the queries, one added;
        // each release hands back what is left, the last frees the signature.
        assert_eq!(
            slot::<extern "system" fn(This) -> u32>(signature, 0x8)(signature),
            6
        );
        let release = slot::<extern "system" fn(This) -> u32>(signature, 0x10);
        for left in [5, 4, 3, 2, 1, 0] {
            assert_eq!(release(signature), left);
        }
    }

    #[test]
    fn creation_without_an_out_pointer_only_probes() {
        let arguments = [[2u32, 4, 1, 1]]; // dispatch 4x1x1 groups
        let desc = Desc {
            stride: 12,
            count: 1,
            arguments: arguments.as_ptr(),
            nodes: 0,
        };
        // A known interface with no out pointer asks whether creation would
        // succeed; the signature is dropped instead of handed out.
        assert_eq!(
            create(
                std::ptr::null(),
                &desc,
                std::ptr::null(),
                &SIGNATURE_IIDS[0],
                std::ptr::null_mut()
            ),
            S_FALSE
        );
        // A null interface id is tolerated: no interface, no signature.
        let mut signature = std::ptr::null();
        assert_eq!(
            create(
                std::ptr::null(),
                &desc,
                std::ptr::null(),
                std::ptr::null(),
                &mut signature
            ),
            E_NOINTERFACE
        );
        assert!(signature.is_null());
    }
}
