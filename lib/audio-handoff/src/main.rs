use datom_codec::{Actualizing, Budget, Compositional, Potential};
use protos::ReaderBudget;
use serde_json::{Value, json};
use std::{env, fs, io, process::ExitCode};

#[derive(Compositional)]
struct ProgramName(String);

#[derive(Compositional)]
struct MicrophoneVolumeSetters(Vec<ProgramName>);

impl ProgramName {
    fn literal(&self) -> String {
        let mut literal = String::new();
        for ch in self.0.chars() {
            if "\\.^$[](){}*+?|".contains(ch) {
                literal.push('\\');
            }
            literal.push(ch);
        }
        literal
    }
}

impl MicrophoneVolumeSetters {
    fn pulse_rule(&self) -> Value {
        let matches = if self.0.is_empty() {
            json!([
                {"application.process.binary": null},
                {"application.process.binary": ""},
                {"application.process.binary": "!~^$"}
            ])
        } else {
            let literals = self.0.iter().map(ProgramName::literal).collect::<Vec<_>>();
            json!([
                {"application.process.binary": null},
                {"application.process.binary": format!("!~^({})$", literals.join("|"))}
            ])
        };
        json!({"pulse.rules": [{
            "matches": matches,
            "actions": {"quirks": ["block-source-volume"]}
        }]})
    }
}

fn run() -> Result<(), Box<dyn std::error::Error>> {
    let [file, limit]: [std::ffi::OsString; 2] = env::args_os().skip(1).collect::<Vec<_>>()
        .try_into().map_err(|_| "expected policy datum path and reading budget")?;
    let text = fs::read_to_string(file)?;
    let maximum: i64 = limit.to_str().ok_or("invalid reading budget")?.parse()?;
    let reader_limit = usize::try_from(maximum).map_err(|_| "invalid reading budget")?;
    let mut budget = Budget {
        remaining: maximum,
        reader: ReaderBudget::try_from(reader_limit).map_err(|_| "invalid reading budget")?,
        depth: 0,
        maximum_depth: maximum
    };
    let volume = Potential::<MicrophoneVolumeSetters>::from(text.as_str())
        .actualize(&mut budget).map_err(|error| format!("{error:?}"))?;
    serde_json::to_writer(io::stdout().lock(), &volume.pulse_rule())?;
    Ok(())
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}
