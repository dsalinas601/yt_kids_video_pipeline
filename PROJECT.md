# PROJECT.md — yt_kids_video_pipeline

> Fuente de verdad: `ARCHITECTURE_BRIEF.md`. Modo de bootstrap: **greenfield** (2026-11-14).

## Identidad

| Campo | Valor |
|---|---|
| Nombre | `yt_kids_video_pipeline` |
| Tipo | Batch-Script / CLI (módulos `.py` locales, ejecución remota en Google Colab Pro GPU sobre Google Drive) |
| Descripción | Pipeline automatizado de postproducción de video para YouTube Kids: acepta grabaciones `.mp4` de 1 pista mezclada (CapCut) o `.mkv` multipista (OBS), analiza eventos multimodales con Gemini API, realiza auditoría COPPA determinista (Whisper + IA) y renderiza el video final con intro, hook, efectos, música y miniatura mediante FFmpeg. |
| Proveedor cloud | GCP (Google AI Studio / Gemini API + Google Colab Pro GPU) |
| Punto de entrada | `src/main.py:run_pipeline` (`python -m src.main --input <video.mp4|video.mkv> --base-dir <dir>`) |

## Objetivo

Automatizar la postproducción de videos de gaming infantil (~30 min) para YouTube Kids. Admite dos modos con detección automática por número de pistas de audio: `.mp4` de pista única mezclada exportado desde CapCut (cámara S25 + captura de pantalla, omitiendo recorte de silencios vía remux sin recodificar) o `.mkv` multipista de OBS (1080p60, Pista 1 = Voz, Pista 2 = Juego, con recorte de silencios vía `auto-editor`). Salida desatendida: `final_video.mp4`, `thumbnail.jpg`, `metadata_and_audit.json`, listos para YouTube Kids.

## Stack técnico

| Aspecto | Elección |
|---|---|
| Lenguaje | Python 3.11+ |
| Testing | `pytest` + `pytest-mock` + `pytest-cov` |
| Formato / Lint | `ruff format .` / `ruff check . --fix` |
| Dependencias | `poetry` (`pyproject.toml`) + `requirements.txt` para Colab |
| Librerías clave | `google-genai`, `pydantic`, `auto-editor`, `faster-whisper`, `Pillow`, `pyyaml` |
| Binarios de sistema | `ffmpeg`, `ffprobe` (vía `subprocess`) |
| Cobertura | Dominio puro 100% · Global 85% |

## Componentes (Arquitectura Hexagonal)

| Capa | Ruta | Responsabilidad |
|---|---|---|
| Domain | `src/domain/` | Entidades, Value Objects, reglas de negocio, constructores puros de expresiones FFmpeg. Sin I/O. |
| Application | `src/application/` | Casos de uso (`ProcessVideoUseCase`) y definición de puertos. |
| Infrastructure | `src/infrastructure/` | Adaptadores: `AutoEditorCliAdapter`, `GeminiApiAdapter`, `GeminiImageAdapter`, `FasterWhisperAdapter`, `FfmpegCliAdapter`, `PillowThumbnailAdapter`, `LocalOrDriveFsAdapter`. |
| Entry point | `src/main.py` | CLI, composición de dependencias (wiring). |

## Alcance

- **Incluye:** ingesta/validación `.mp4` (pista única mezclada, `MIXED_SINGLE_TRACK`) y `.mkv` (multipista, `SPLIT_TRACKS`), `clean_base.mp4` (remux lossless en 1 pista o recorte de silencios `0:a:0` en 2+ pistas), proxy 360p/15fps, transcripción Whisper + auditoría COPPA determinista por receta YAML (`recipes/kids_gaming.v1.yaml`), extracción estructurada con Gemini (`hook_clip`, `dynamic_events`, `ad_segments`, `safety_flags`, `metadata`), render FFmpeg `filter_complex` con normalización `fps`/`setsar=1` (`h264_nvenc` / fallback `libx264`), miniatura IA con máscara de facecam superior izquierda y fallback clásico con Pillow.
- **Fuera de alcance:** subida a YouTube Data API v3, lienzo doble 3840x1080, GUI/web, exportación XML/EDL, subtítulos palabra por palabra, fine-tuning, procesamiento en tiempo real, pista auxiliar externa de voz (`--voice-audio` / `voz.wav`), posición configurable de facecam (fija arriba-izquierda).

## Documentos del harness

- [`docs/architecture.md`](docs/architecture.md) — capas, matriz de dependencias, restricciones de I/O, reglas de negocio.
- [`docs/adr/001-ingesta-mp4-pista-unica.md`](docs/adr/001-ingesta-mp4-pista-unica.md) — decisión arquitectónica de soporte `.mp4` pista única.
- [`docs/conventions.md`](docs/conventions.md) — estilo, nombres, testing.
- [`docs/verification.md`](docs/verification.md) — cómo se verifica una feature.
- [`CHECKPOINTS.md`](CHECKPOINTS.md) — criterios de calidad.
- [`init.ps1`](init.ps1) — gatekeeper principal (Windows PowerShell 5.1; `init.sh` legado).
- [`feature_list.json`](feature_list.json) — máquina de estados de features.
- [`progress/`](progress/) — sesión actual e historial.
