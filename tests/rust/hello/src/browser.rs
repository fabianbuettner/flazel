#[unsafe(no_mangle)]
pub extern "C" fn letters(name: u32) -> usize {
    serde_json::json!({ "name": name }).to_string().len()
}
