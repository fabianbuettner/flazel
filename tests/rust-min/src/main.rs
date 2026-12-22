fn main() {
    // A let chain: an error before edition 2024.
    if let Some(word) = "ok".split(' ').next()
        && word == "ok"
    {
        println!("flazel rust {word}");
    }
}
