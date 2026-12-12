# yt_kids_video_pipeline

> Pipeline automatizado de postproducción de video para YouTube Kids que procesa grabaciones `.mp4` de una pista mezclada (CapCut) o `.mkv` multipista (OBS), analiza mejores momentos y anuncios con Gemini API, aplica auditoría COPPA determinista (Whisper + reglas + IA) y renderiza el video final con intro, hook, efectos, música y miniatura mediante FFmpeg.

| | |
|---|---|
| **Estado** | Completado (13/13 tareas implementadas y verificadas) |
| **Responsable** | NO DOCUMENTADO (sin equipo ni autores definidos en `PROJECT.md` ni `pyproject.toml`) |
| **Repositorio** | NO DOCUMENTADO (sin remoto Git configurado) |
| **Última actualización** | 2026-12-12 |

> ⚠️ NO DOCUMENTADO: Responsable del proyecto y URL del repositorio remoto.

## 1. Propósito

Automatiza la postproducción de videos de gaming infantil (~30 minutos) para YouTube Kids, generando de forma desatendida `final_video.mp4`, `thumbnail.jpg` y `metadata_and_audit.json`, con soporte para GPU NVIDIA en Google Colab Pro (`h264_nvenc`) o fallback automático a CPU local (`libx264`).

El pipeline detecta automáticamente el modo de entrada según las pistas de audio del archivo:

- **MP4 de CapCut (1 pista de audio mezclada, `MIXED_SINGLE_TRACK`):** pensado para grabar cámara y voz con el teléfono, grabar la pantalla en tablet o PC, unir ambos en CapCut y entregar el `.mp4` al pipeline. Omite el recorte automático de silencios (remux sin recodificar) y ejecuta intro, hook, mejores momentos con zooms y texto, corte de anuncios, música de fondo con efectos, auditoría COPPA y miniatura IA con facecam real.
- **MKV de OBS (2 o más pistas separadas, `SPLIT_TRACKS`):** conserva retrocompatibilidad completa con grabaciones multipista (Pista 1 voz, Pista 2 juego), incluyendo recorte automático de silencios sobre la voz y balance independiente (-14 LUFS voz / -26 LUFS juego).

Quedan fuera de alcance la subida automática mediante YouTube Data API v3, lienzo doble `3840x1080`, interfaz gráfica o web, exportación XML/EDL, subtítulos palabra por palabra, fine-tuning, procesamiento en tiempo real, pista auxiliar externa de voz (`voz.wav`) y posición configurable de facecam (siempre arriba a la izquierda).

## 2. Guía rápida para exportar desde CapCut

Sigue estos 4 pasos al unir tu video del teléfono y el del juego en CapCut antes de pasarlo al pipeline:

1. **Tamaño y formato:** usa relación de aspecto **16:9** (horizontal) y exporta en **1080p**, **MP4**, a **30 fps o 60 fps** constantes.
2. **Posición de la cámara:** coloca el video de tu cara siempre en la **esquina superior izquierda**, ocupando aproximadamente un cuarto del ancho y un tercio del alto de la pantalla. Así los zooms y la miniatura encuadran tu cara correctamente.
3. **Volumen del juego:** baja el volumen del clip del juego a **25% o 30%** y deja el clip de tu cámara/voz al **100%**. El pipeline nivelará el volumen final del video completo automáticamente.
4. **Tiempos muertos (opcional):** como en un MP4 el sonido del juego no permite detectar silencios automáticamente, el pipeline no recorta pausas en este modo; si hay ratos muy largos sin hablar, recórtalos rápido en CapCut antes de exportar.

## 3. Casos de uso

| Actor | Objetivo | Resultado esperado | Feature |
|---|---|---|---|
| Motor de dominio | Validar entidades inmutables, `AudioLayout`, duración del hook, anuncios y eventos | Acepta 1 pista (`MIXED_SINGLE_TRACK`) o 2+ (`SPLIT_TRACKS`), rechaza 0 pistas, ajusta hook a `[8.0, 15.0]` s y descarta eventos solapados | `1`, `10`, `13` |
| Constructor de filtros | Generar expresiones deterministas `filter_complex` de FFmpeg sin I/O | Extrae hook al `00:00`, normaliza `fps`/`setsar=1`, concatena `intro.mp4` y gameplay, aplica zoom `x=0,y=0`, SFX, `drawtext`, corte de anuncios, audio adaptado al layout y mute COPPA | `2`, `9`, `10`, `13` |
| Caso de uso | Orquestar las 5 etapas con caché idempotente y receta versionada | En 1 pista remuxea sin `auto-editor`; en 2+ pistas recorta silencios; invalida caché si cambia `clean_base.mp4` o `recipe_hash`; registra `audio_layout` y `silence_removal` en la auditoría | `3`, `8`, `12`, `13` |
| Adaptadores CLI y disco | Gestionar carpetas y ejecutar `auto-editor` y `ffmpeg` de forma segura | Subprocesos `list[str]` sin `shell=True`, remux lossless `-c copy`, proxy de 1 o 2 pistas, filtro vocal para Whisper en 1 pista y `h264_nvenc` con fallback `libx264` | `4`, `7`, `8`, `13` |
| Adaptadores IA, Whisper e imagen | Auditar COPPA de forma determinista, analizar con Gemini y generar miniatura | Transcribe con `faster-whisper`, aplica reglas léxicas/PII + Gemini con fallback de modelos y limpieza `finally`, estiliza miniatura IA enmascarando facecam con fallback clásico | `5`, `11`, `12` |
| Operador CLI | Ejecutar el pipeline en local o Colab con revisión opcional | Soporta `--input` (`.mp4`/`.mkv`), `--base-dir`, `--recipe`, `--stop-after-plan` y `--force-reanalyze`, leyendo `GEMINI_API_KEY` solo desde entorno | `6`, `12`, `13` |

## 4. Flujo principal

```mermaid
sequenceDiagram
  autonumber
  actor OP as Operador
  participant UC as ProcessVideoUseCase
  participant FF as FfmpegCliAdapter
  participant AE as AutoEditorCliAdapter
  participant AI as Whisper y Gemini
  participant TH as Imagen y Pillow
  participant FS as LocalOrDriveFsAdapter

  OP->>UC: execute(video.mp4 o video.mkv)
  UC->>FF: probe_recording(input)
  alt 0 pistas de audio
    FF-->>UC: InvalidAudioTracksError
    UC-->>OP: Aborta inmediatamente
  else 1 pista (MIXED) o 2+ pistas (SPLIT)
    UC->>FS: ensure_video_directories(video_id)
    alt Sin clean_base.mp4 en caché
      alt SPLIT_TRACKS (OBS)
        UC->>AE: remove_silences(0:a:0)
        AE-->>UC: CleanVideo
      else MIXED_SINGLE_TRACK (CapCut)
        UC->>FF: remux_to_clean_base(-c copy)
        FF-->>UC: CleanVideo
      end
    else clean_base.mp4 en caché
      UC->>FF: probe_clean_video(clean_base.mp4)
    end
    alt Sin plan vigente o force_reanalyze
      UC->>FF: extract_voice_track + generate_proxy
      UC->>AI: Transcripción COPPA + análisis Gemini
      Note right of AI: finally: files.delete()
      AI-->>UC: EditorialPlan + tokens
      UC->>FS: save_editorial_plan + editorial_review
    else editorial_plan.json en caché
      UC->>FS: load_editorial_plan()
    end
    UC->>FF: render_final_video(filter_complex + fps/SAR)
    UC->>FF: extract_frame(thumbnail_timestamp)
    UC->>TH: máscara facecam + arte IA (fallback clásico)
    UC->>FS: save_metadata_and_audit(COPPA + layout)
    UC-->>OP: PipelineOutput
  end
```

`ProcessVideoUseCase` inspecciona el archivo con `ffprobe` (pasos 1–4) y aborta solo si tiene 0 pistas de audio; según el `AudioLayout` detectado ejecuta `auto-editor` (OBS multipista) o remux lossless sin recorte de silencios (CapCut pista única), ejecuta transcripción COPPA + análisis multimodal sobre proxy 360p/15fps con limpieza en `finally`, renderiza el grafo `filter_complex` normalizando FPS/SAR para `concat`, y genera miniatura IA (con fallback clásico) junto a `metadata_and_audit.json`.

## 5. Arquitectura

```mermaid
flowchart TB
  OP([Operador CLI]):::actor

  subgraph MAIN["Entrada (src/main.py)"]
    CLI[run_pipeline y wiring]:::actor
  end

  subgraph APP["Aplicación (src/application)"]
    UC[ProcessVideoUseCase]:::servicio
    PORTS[7 Puertos Protocol]:::servicio
  end

  subgraph DOM["Dominio (src/domain)"]
    MODELS[Entidades, AudioLayout y COPPA]:::servicio
    FFBUILD[Builder filter_complex]:::servicio
  end

  subgraph INFRA["Infraestructura (src/infrastructure)"]
    FS[(LocalOrDriveFsAdapter)]:::dato
    MEDIA[Ffmpeg y AutoEditor]:::servicio
    AI[Gemini, Imagen y Whisper]:::servicio
    THUMB[PillowThumbnailAdapter]:::servicio
  end

  EXT_BIN[[ffmpeg y auto-editor]]:::externo
  EXT_API[[Gemini API y Whisper]]:::externo

  OP -->|CLI args| CLI
  CLI --> UC
  UC --> MODELS
  UC --> FFBUILD
  UC --> PORTS
  FS -.-> PORTS
  MEDIA -.-> PORTS
  AI -.-> PORTS
  THUMB -.-> PORTS
  MEDIA -->|subprocess| EXT_BIN
  AI -->|File API / local| EXT_API

  classDef actor fill:#E0F2FE,stroke:#0369A1,color:#0C4A6E,stroke-width:2px
  classDef servicio fill:#EDE9FE,stroke:#6D28D9,color:#2E1065,stroke-width:2px
  classDef dato fill:#DCFCE7,stroke:#15803D,color:#14532D,stroke-width:2px
  classDef externo fill:#FEF3C7,stroke:#B45309,color:#78350F,stroke-width:2px,stroke-dasharray:5 3
```

El sistema sigue Arquitectura Hexagonal (Ports & Adapters): las dependencias apuntan desde `src/main.py` y `src/infrastructure/` hacia `src/application/` y `src/domain/`, manteniendo el dominio puro sin I/O y sin acoplamiento directo entre adaptadores.

| Capa o módulo | Responsabilidad | Puede depender de |
|---|---|---|
| `src/domain/` | Entidades inmutables, `AudioLayout`, receta YAML, reglas COPPA y builder puro `filter_complex` | `stdlib` y `pydantic` (cero I/O) |
| `src/application/` | 7 puertos `Protocol` y orquestación secuencial en `ProcessVideoUseCase` | `src/domain/`, `stdlib`, `logging` |
| `src/infrastructure/` | Adaptadores de disco, `auto-editor`, `ffmpeg`, Gemini API/Image, `faster-whisper` y Pillow | `src/domain/`, `src/application/ports.py` |
| `src/main.py` | CLI `argparse`, logging estructurado, lectura de `GEMINI_API_KEY` y wiring | Todas las capas |

## 6. Requisitos previos

| Herramienta | Versión | Para qué |
|---|---|---|
| Python | `>= 3.11` | Ejecución del pipeline y suite de pruebas |
| `ffmpeg` y `ffprobe` | Sistema (PATH) | Inspección, remux lossless, proxy 360p/15fps, extracción vocal/fotograma y render |
| `auto-editor` | `29.3.1` | Recorte de silencios solo en grabaciones multipista (`SPLIT_TRACKS`) |
| `pydantic`, `Pillow`, `PyYAML`, `google-genai`, `faster-whisper` | Ver `requirements.txt` | Validación, miniatura, receta YAML, Gemini File API/Image y transcripción COPPA |
| `pytest`, `pytest-cov`, `ruff` | Ver `requirements-dev.txt` | Pruebas automatizadas, cobertura y formato/lint |

## 7. Instalación y ejecución

**Validar entorno y calidad con el gatekeeper (Windows PowerShell)**

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\init.ps1
```

**Consultar ayuda de la interfaz CLI**

```powershell
python -m src.main --help
```

**Ejecutar el pipeline sobre un `.mp4` de CapCut (o un `.mkv` de OBS)**

```powershell
python -m src.main --input C:\ruta\pipeline\01_raw\episodio.mp4 --base-dir C:\ruta\pipeline --recipe recipes/kids_gaming.v1.yaml
```

**Modo revisión previa antes de renderizar (recomendado para revisar hook y COPPA)**

```powershell
python -m src.main --input C:\ruta\pipeline\01_raw\episodio.mp4 --base-dir C:\ruta\pipeline --recipe recipes/kids_gaming.v1.yaml --stop-after-plan
```

Para forzar la regeneración del proxy y un nuevo análisis en Gemini aun cuando exista `editorial_plan.json` en caché, añade `--force-reanalyze`.

Resultado esperado en `03_output/{video_id}/`: `final_video.mp4`, `thumbnail.jpg`, `metadata_and_audit.json` y `pipeline.log`. Además se genera `02_staging/{video_id}/editorial_review.md` con el resumen legible de hook, anuncios y alertas COPPA.

## 8. Configuración

| Variable | Obligatoria | Descripción |
|---|---|---|
| `GEMINI_API_KEY` | Sí (si requiere análisis) | Clave de API de Google AI Studio leída solo desde entorno; nunca se registra en logs. Si `editorial_plan.json` ya existe en caché sin `--force-reanalyze`, puede omitirse. |
| `COVERAGE_THRESHOLD` | No | Umbral mínimo de cobertura global exigido por `init.ps1` (por defecto `85`). |
| `DOMAIN_COVERAGE_THRESHOLD` | No | Umbral mínimo de cobertura para `src/domain/` en `init.ps1` (por defecto `100`). |

## 9. Pruebas

```powershell
python -m pytest tests/ --cov=src --cov-report=term-missing
```

La suite cuenta con 105 pruebas automatizadas (unitarias en `tests/unit/` e integración con dobles en `tests/integration/infrastructure/`) con 100.00% de cobertura en `src/domain/` y 100.00% global. No realizan llamadas reales a red ni requieren binarios externos en CI porque subprocesos y SDKs están mockeados; la prueba de humo end-to-end con video real se ejecuta manualmente según `docs/verification.md`.

## 10. Estructura del repositorio

```text
yt_kids_video_pipeline/
├── src/
│   ├── main.py                              # Punto de entrada CLI, logging y wiring
│   ├── domain/                              # Entidades, AudioLayout, receta, reglas COPPA y builder FFmpeg
│   ├── application/                         # 7 puertos Protocol y ProcessVideoUseCase
│   └── infrastructure/                      # Adaptadores de disco, auto-editor, ffmpeg, Gemini, Whisper y Pillow
├── tests/
│   ├── unit/                                # Pruebas puras de dominio, caso de uso y CLI
│   └── integration/infrastructure/          # Pruebas de adaptadores con subprocess/SDK mockeados
├── recipes/                                 # Hoja de ruta editorial versionada (kids_gaming.v1.yaml)
├── docs/                                    # Arquitectura, ADR-001, convenciones, verificación, diagramas y wiki
├── progress/                                # Análisis, planes, reportes de impl/review, historial y estado
├── .harness/                                # Validador harness-check.ps1
├── init.ps1                                 # Gatekeeper principal (Windows PowerShell 5.1)
├── init.sh                                  # Gatekeeper legado (bash/Colab)
├── feature_list.json                        # Registro y estado de las 13 tareas
├── pyproject.toml                           # Configuración de poetry, ruff, pytest y coverage
├── requirements.txt                         # Dependencias de runtime para Colab/local
└── requirements-dev.txt                     # Dependencias de desarrollo y pruebas
```

## 11. Decisiones y limitaciones conocidas

| Tipo | Detalle | Origen |
|---|---|---|
| Decisión | Soporte dual con detección automática (`AudioLayout`): 1 pista `.mp4` CapCut omite `auto-editor` (remux lossless `-c copy`) y normaliza `fps`/`setsar=1` antes de `concat`; 2+ pistas `.mkv` OBS mantiene el flujo multipista | `docs/adr/001-ingesta-mp4-pista-unica.md` |
| Decisión | Auditoría COPPA determinista (`faster-whisper` + léxico/PII en `recipes/kids_gaming.v1.yaml`) combinada con Gemini y padding de seguridad de 0.5 s | `docs/architecture.md` |
| Decisión | Facecam fija en esquina superior izquierda (`FACECAM_REGION`); pista externa `voz.wav` descartada por simplicidad operativa | `docs/adr/001-ingesta-mp4-pista-unica.md` |
| Limitación | En MP4 de pista única el silenciado COPPA `CRITICAL` silencia voz y juego en ese tramo, el balance voz/juego se define en CapCut y efectos fuertes del juego pueden reducir parcialmente la precisión de Whisper (mitigado con prefiltrado vocal `100–7500 Hz`) | `docs/adr/001-ingesta-mp4-pista-unica.md` |
| Limitación | No incluye subida a YouTube Data API v3, lienzo doble `3840x1080`, GUI ni subtítulos palabra por palabra | `PROJECT.md` |

## 12. Solución de problemas

| Síntoma | Causa probable | Solución |
|---|---|---|
| Error `InvalidAudioTracksError` inmediato | El archivo `.mp4` o `.mkv` de entrada tiene 0 pistas de audio (video mudo) | Verificar que la exportación en CapCut o grabación en OBS incluya al menos una pista de audio |
| Código de salida `1` con mensaje de `GEMINI_API_KEY` | Falta la variable de entorno al requerir análisis multimodal | Definir `GEMINI_API_KEY` en el entorno o usar caché vigente de `editorial_plan.json` sin `--force-reanalyze` |
| La cámara sale cortada en zooms o miniatura | La cámara en CapCut no se colocó en la esquina superior izquierda | Ubicar la facecam arriba a la izquierda (~28% ancho por 30% alto) y volver a exportar |
| Renderizado usa `libx264 -preset ultrafast` en lugar de GPU | El binario `ffmpeg` del entorno no reporta `h264_nvenc` | Ejecutar en entorno con GPU NVIDIA y compilación NVENC (Google Colab Pro GPU) |
| `clean_base.mp4` incompleto tras desconexión de Colab | El entorno se desconectó mientras se generaba `clean_base.mp4` | Al reintentar, el caso de uso detecta el archivo corrupto en `ffprobe` y lo regenera automáticamente |

## 13. Mantenimiento

Las fuentes editables de los diagramas viven en `docs/diagrams/src/arquitectura.mmd` y `docs/diagrams/src/flujo-principal.mmd` y deben coincidir con los bloques Mermaid de este README.

Para regenerar los bloques listos para publicar en SharePoint (`docs/wiki/`), ejecutar el script `split_wiki.py --strict` del skill `documenter`.

Contacto o soporte: NO DOCUMENTADO (sin canal de soporte definido en los artefactos del proyecto).
