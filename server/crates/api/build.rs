fn main() {
    // sqlx::migrate! embeds the directory at compile time, including newly added files.
    println!("cargo:rerun-if-changed=migrations");
}
