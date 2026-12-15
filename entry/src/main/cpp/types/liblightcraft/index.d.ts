export const init: (config: string, callback: (id: number, message: string, data: ArrayBuffer) => void) => void;
export const input: (event: string) => void;
// Answer a pending platform request (id > 0). `text` is the chosen path / JSON result,
// `data` carries binary payloads (e.g. export bytes the Rust side asked to write).
export const reply: (id: number, ok: boolean, text: string, data: ArrayBuffer) => void;
export const active: (active: boolean) => void;
export const close: () => void;
// Native input method (IME) control. The keyboard is attached at init; `imeKeyboard` pops or
// retracts it (the Rust worker calls this through the "keyboard" notify on text-edit focus).
export const imeKeyboard: (show: boolean) => void;
// Attach the native input method (idempotent; already done at init). Returns true on success.
export const imeAttach: () => boolean;
