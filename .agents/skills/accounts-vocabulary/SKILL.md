---
name: accounts-vocabulary
description:
  Account and model terms for code and documents. Load before you change or review accounts, models,
  credentials, public metadata, provider terminology, or vendor terminology.
user-invocable: false
---

# Account and model vocabulary

## Models

- **author**: The slug before the slash in an OpenRouter or Tinker model id, as in `openai` of
  `openai/gpt-5.6-sol`. OpenRouter keeps `provider` for the company that serves a request.
- **public metadata**: The window, output limit, effort, thinking, tool, type, and protocol facts of
  a model in the models.dev document of its provider. Drinky stores them in `metadata.json`. Never
  write **OpenRouter** for that source.

`OpenRouter` names the provider alone.

## Accounts

A key account uses the provider identifier of models.dev, as in `anthropic`. A login account uses
the models.dev identifier of its route, as in `openai-codex`. A login account without such a route
adds its product to the provider identifier, as in `anthropic-claude`. The `server` account has no
models.dev provider, because the user names each server in the config. The `id` field of a table row
is the only spelling of an identifier. A model under an account reads `account/model`.

- **vendor**: The `Account.Vendor` tag: `anthropic`, `openai`, `xai`, `openrouter`, `deepseek`,
  `thinkingmachines`, `server`, or `mistral`.
- **plan**: A consumer subscription, as in Claude Pro or Max, ChatGPT, and SuperGrok.
- **api**: The developer API of the vendor, billed per token.
- **server**: A server that the user names in the `servers` map of the config. A model of a server
  reads `server/<server>/<model>`.
