# Hermes Agent as a built-in agent

## Intent

A user asked for Hermes Agent (Nous Research) as a supported agent CLI, partly so they can drive their own
OpenAI-compatible model server (vLLM) from Alloy. Hermes speaks ACP over stdio (`hermes acp`) and can itself point at
a custom endpoint, so a built-in preset gives them both today.

## Goals / non-goals

- Goal: Hermes appears in the New Session menu and Settings › Agents like Codex, Gemini, OpenCode and Goose, with
  detection, install hint and sign-in working through the existing paths.
- Goal: document how to use your own OpenAI-compatible server through Hermes.
- Non-goal: Alloy choosing Hermes's model or writing `~/.hermes/config.yaml`.
- Non-goal: plugin-contributed agents and Alloy's own agent (separate designs, next).

## Approaches

1. **Built-in preset (picked).** One `AgentDefinition` in `AgentPresets`; everything else (detection on the login PATH
   and `~/.local/bin`, Keychain secrets, terminal login card, history/resume) already exists.
2. Document it as a custom agent ("Add agent..."). Rejected: the ask is that Hermes is supported out of the box.

## Design

- `AgentPresets.all` gains `AgentDefinition(id: "hermes", name: "Hermes Agent", command: "hermes", args: ["acp"],
  installHint: "curl -fsSL https://hermes-agent.nousresearch.com/install.sh | bash", isPreset: true)`, appended last.
- Sign-in: Hermes advertises a `terminal` auth method (`hermes acp --setup`); the existing login card handles it.
- `ACPPathPolicy.protectedDirectoryNames` gains `hermes` (our call, matching `.codex`, `.goose`, `.gemini`).
- Tests: `AgentPresetTests` (ids and command line), `AgentDetectorTests` (Hermes keeps its `acp` args).
- Docs: Hermes row in `docs/acp.md`'s table and the protected-path list; a "Your own model server" note (Hermes
  `config.yaml` `model.provider: custom` + `base_url`; vLLM needs `--enable-auto-tool-choice --tool-call-parser`);
  Hermes named in `README.md`'s agent lists.
- Verification: build, full test suite, then a live Hermes session in Alloy on this Mac.
