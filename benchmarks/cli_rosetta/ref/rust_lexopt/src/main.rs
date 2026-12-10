fn main() -> Result<(), lexopt::Error> {
    use lexopt::prelude::*;
    let mut name = String::from("world");
    let mut p = lexopt::Parser::from_env();
    while let Some(arg) = p.next()? {
        match arg {
            Long("name") => name = p.value()?.string()?,
            Short('V') | Long("version") => { println!("0.1.0"); return Ok(()); }
            _ => return Err(arg.unexpected()),
        }
    }
    println!("hello {name}");
    Ok(())
}
