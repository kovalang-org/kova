use super::args::Flags;

#[test]
fn parse_args() {
    // Ok: the positionals, kind and force; Err: what the error says.
    type Want = Result<(Vec<String>, &'static str, bool), &'static str>;
    fn ok(pos: &[&str], kind: &'static str, force: bool) -> Want {
        Ok((pos.iter().map(|p| p.to_string()).collect(), kind, force))
    }
    let cases: [(&[&str], Want); 11] = [
        (&["x", "--kind", "bug"], ok(&["x"], "bug", false)),
        (&["--kind=bug", "x"], ok(&["x"], "bug", false)),
        (&["-kind", "bug", "x", "-force"], ok(&["x"], "bug", true)),
        (
            &["1", "-20% p95; tests green"],
            ok(&["1", "-20% p95; tests green"], "", false),
        ),
        (
            &["1", "-x", "--bogus", "-"],
            ok(&["1", "-x", "--bogus", "-"], "", false),
        ),
        (&["x", "--kind", "-y"], ok(&["x"], "-y", false)),
        (
            &["--force", "--", "--kind", "a"],
            ok(&["--kind", "a"], "", true),
        ),
        (&["x", "--kind"], Err("flag needs an argument")),
        (&["x", "--force=maybe"], Err("invalid boolean value")),
        (&["x", "-h"], Err("help requested")),
        (&["--help"], Err("help requested")),
    ];
    for (args, want) in cases {
        let args: Vec<String> = args.iter().map(|a| a.to_string()).collect();
        let mut flags = Flags::new(&["kind"], &["force"]);
        let got = super::args::parse_args(&mut flags, &args, "ape t");
        match want {
            Err(msg) => {
                let err = got.err().map(|e| e.to_string()).unwrap_or_default();
                assert!(
                    err.contains(msg) && err.contains("usage: ape t"),
                    "{args:?}: err = {err}; want {msg:?} and the usage"
                );
            }
            Ok(want) => {
                let pos = got.unwrap_or_else(|err| panic!("{args:?}: {err}"));
                assert_eq!(
                    (pos, flags.get("kind"), flags.is_set("force")),
                    want,
                    "{args:?}"
                );
            }
        }
    }
}
