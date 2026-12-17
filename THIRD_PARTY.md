# Credits and third-party terms

The [Cloudy license](LICENSE) covers original code and technical documentation. This page identifies separate terms for components and downloads. A reference to a product or a project does not imply endorsement.

| Component | Where it appears | Terms and notices |
| --- | --- | --- |
| [OpenSkydive](https://github.com/Mars-CRM-Agent/OpenSkydive/tree/9c7f01324526db1e90101a2d7f0b9504829da1be) | The task scheduler, MCP registration and parts of screen text grouping are adaptations. [File-by-file credits](tools/WindowMCP/README.md#source-and-licenses) | [MIT license](tools/WindowMCP/OpenSkydive-LICENSE) |
| MCP SDK and bundled dependencies | Optional multi-window tools | [Third-party notices](tools/WindowMCP/CloudyWindowNotices.txt) |
| WeSpeaker via pyannote and Fluid Inference | Speaker matching, included in the DMG and fetched separately for source builds | [Attribution](App/Resources/VoiceMatch/Attribution.txt) · [CC BY 4.0](App/Resources/VoiceMatch/LICENSE) · [Notice](App/Resources/VoiceMatch/NOTICE.md) |
| Qwen3.5 and llama.cpp | Optional local planner and runtime, downloaded during [setup](docs/local-setup.md) | [Model license](tools/local-models/licenses/Qwen3.5-Apache-2.0.txt) · [Runtime license](tools/local-models/licenses/llama.cpp-MIT.txt) |
| NVIDIA Parakeet TDT 0.6B v3 | Optional local transcription model | [Attribution and conversion notes](tools/local-speech/NOTICE.md) |
| [Stockfish](https://stockfishchess.org/) | Optional local chess engine | [Source and license](https://github.com/official-stockfish/Stockfish/blob/master/Copying.txt) · [Installation details](docs/local-setup.md) |
| Fredoka and Knewave | Website fonts | [Fredoka OFL](Website/fonts/Fredoka-OFL.txt) · [Knewave OFL](Website/fonts/Knewave-OFL.txt) |

The repository excludes model weights, private recordings and account credentials. The website contains project artwork and a staged demonstration. Its video, previews, mascot, illustrations and other media fall outside the software license. Check the applicable rights before reusing them.

## Design references

Cloudy is an independent project inspired by [OpenAI Skydive](https://openai.com/index/meet-skydive/). We also studied [Freefall](https://github.com/walidboulanouar/freefall) and [DeskDive](https://github.com/lymvista/DeskDive) when comparing voice, timing and window control. The links identify references, separate from the adapted components above.
