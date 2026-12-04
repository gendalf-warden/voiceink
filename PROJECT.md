# VoiceInk — Локальная голосовая диктовка для macOS

## Что это

Нативное macOS menu bar приложение для голосовой диктовки. Полностью локальное, заменяет платный Wispr Flow ($15/мес). Нажал горячую клавишу — говоришь — отпустил — текст вставляется в активное поле любого приложения.

## Текущий статус: Рабочий MVP + .app бандл

Приложение полностью функционально, используется ежедневно для реальной диктовки. Собирается в автономный .app бандл (~3.5 GB) со всеми зависимостями внутри.

**Производительность:** ASR ~1.0-1.3s + LLM ~0.3s = **~1.3-1.6s** от конца речи до вставки текста.

**Все машины:** Whisper + LLM пунктуация работают на M3 Max 36GB, M4 24GB.

---

## Стек

| Компонент | Технология | Детали |
|-----------|-----------|--------|
| Приложение | Swift 5.9, macOS 13+ | SPM, 19 файлов + 27 тестов, ~600 KB binary |
| Menu bar | NSStatusBar + NSMenu | Анимированные иконки состояния |
| Горячая клавиша | CGEventTap | Fn по умолчанию, modifier+key или Fn-only (300ms порог), auto-retry |
| Запись | AVAudioEngine | 16kHz mono PCM → WAV |
| ASR | whisper-server (subprocess) | :8178, large-v3-turbo-q5_0, Metal+CoreML |
| LLM (bundled) | llama-server (subprocess) | :8179, qwen2.5:3b, /v1/chat/completions |
| LLM (fallback) | Ollama (HTTP) | :11434, qwen2.5:3b, /api/generate |
| Вставка | NSPasteboard + CGEvent | Cmd+V, keyboard layout-aware, clipboard restore |
| Файл-транскрипция | AVFoundation | mp3/wav/m4a/mp4/mov → 16kHz WAV → whisper → LLM |
| Конфиг | ~/.config/voiceink/config.json | Codable, auto-detect paths, hot reload |
| Логи | ~/.config/voiceink/voiceink.log | Rotation 1MB, async I/O |
| Splash | NSWindow floating | Progress bar с 5 вехами загрузки |

## Архитектура

```
Pipeline:  Hotkey → Record → ASR (whisper) → LLM (llama/ollama, optional) → Paste
File:      Pick file → Convert (AVFoundation) → ASR (whisper) → LLM (optional) → Show result

                        ┌─────────────┐
                        │  main.swift │
                        └──────┬──────┘
                               │
    ┌──────────┐        ┌──────▼──────┐        ┌──────────────────┐
    │  Config  ├───────►│ AppDelegate │◄───────│SettingsWindow    │
    └──────────┘  load  │ (оркестр.)  │changed │HotkeyRecorderField│
                        └──┬──┬──┬───┘        └──────────────────┘
          ┌────────────────┘  │  └────────────────┐
          │                   │                   │
    ┌─────▼──────┐    ┌──────▼───────┐    ┌──────▼──────┐
    │HotkeyManager│    │AudioRecorder │    │StatusBar    │
    │CGEventTap   │    │AVAudioEngine │    │NSStatusBar  │
    │Fn / mod+key │    │16kHz WAV     │    │Animated     │
    │auto-retry   │    └──────────────┘    └─────────────┘
    └─────────────┘

    ┌─────────────┐    ┌──────────────┐    ┌──────────────┐
    │ Transcriber  │    │ LlamaClient  │    │ OllamaClient │
    │ HTTP POST    │    │/v1/chat/comp │    │/api/generate │
    │ timeout cfg  │    │stderr capture│    │              │
    └──────┬──────┘    └──────┬───────┘    └──────┬───────┘
           │                  │                   │
    ┌──────▼──────┐    ┌──────▼───────┐    ┌──────▼───────┐
    │whisper-server│    │ llama-server │    │   Ollama     │
    │:8178 (subpr.)│    │:8179 (subpr.)│    │:11434 (ext.) │
    │large-v3-turbo│    │qwen2.5:3b   │    │fallback      │
    └─────────────┘    └──────────────┘    └──────────────┘

    ┌─────────────────────────┐
    │ FileTranscriptionManager│
    │ AudioConverter          │
    │ TranscriptionResultWin  │
    └─────────────────────────┘

    ┌─────────────┐    ┌──────────────┐    ┌─────────────┐
    │TextInserter │    │  KeyMap      │    │   Logger    │
    │Cmd+V paste  │    │keyCodes,    │    │singleton,   │
    │layout-aware │    │mod symbols  │    │file+stdout  │
    └─────────────┘    └──────────────┘    └─────────────┘

    ┌──────────────────┐
    │SplashWindow      │
    │progress bar,     │
    │5 milestones      │
    └──────────────────┘
```

## Файлы

```
Sources/
├── VoiceInk/
│   └── main.swift                      # Entry point, NSApplication .accessory
└── VoiceInkLib/                        # 29 файлов
    ├── AppDelegate.swift               # Оркестратор, pipeline, state machine, first-run → splash
    ├── AppState.swift                  # enum: idle/recording/transcribing/postProcessing/error
    ├── AsyncSemaphore.swift            # actor-семафор для лимита concurrency
    ├── AudioConverter.swift            # AVFoundation: audio/video → 16kHz mono WAV, чанки по тишине
    ├── AudioRecorder.swift             # AVAudioEngine → 16kHz mono WAV, trim / peak / isSilent
    ├── Config.swift                    # Codable, auto-detect, bundle-aware, loopback-only Ollama
    ├── ConfigChangeEffects.swift       # Чистые side effects смены конфига (тестируемо)
    ├── FileTranscriptionManager.swift  # Файловая транскрипция: язык, ASR+LLM pipeline, отмена
    ├── FirstRunWindowController.swift  # Wizard: Microphone + Accessibility permissions
    ├── HotkeyManager.swift             # CGEventTap, Fn-only (PTT vs Fn+combo), auto-retry Accessibility
    ├── KeyMap.swift                    # Key codes ↔ names, modifier symbols
    ├── LlamaClient.swift               # Bundled llama-server, /v1/chat/completions, Metal backend
    ├── Logger.swift                    # Singleton, rotation 1MB, 0600, diagnostic-баннер
    ├── ModelDownloadWindowController.swift  # Прогресс загрузки моделей при первом запуске
    ├── ModelManager.swift              # Загрузка моделей (models-v1), SHA-256 fail-closed
    ├── OllamaClient.swift              # Ollama fallback, generate API
    ├── PostProcessingMode.swift        # off / smart / translate + prompts, протокол LLMProcessor
    ├── PostProcessingPipeline.swift    # Применение режима через LLMProcessor + guards
    ├── ProcessHygiene.swift            # Orphan whisper/llama-server: exact path + path-verified port
    ├── ReplacementsWindowController.swift   # Редактор словаря замен
    ├── SettingsWindowController.swift  # Настройки: хоткей, режимы «Диктовка» / «Файлы», перевод
    ├── SplashWindowController.swift    # Splash окно с progress bar и вехами
    ├── StatusBarController.swift       # Menu bar icons, animation, info menu + version
    ├── StringExtensions.swift          # stripCombiningAccents() и другие расширения String
    ├── TextInserter.swift              # Clipboard + CGEvent Cmd+V, layout-aware
    ├── TextReplacer.swift              # Пользовательские замены (word-boundary)
    ├── Transcriber.swift               # whisper-server + HTTP, watchdog, детект языка, фильтры
    ├── TranscriptionResultWindowController.swift  # Окно результата файловой транскрипции
    └── UpdateController.swift          # Sparkle 2.x, «Check for Updates…»

Tests/
└── VoiceInkTests/                      # 156 юнит-тестов + opt-in e2e и model bench
    ├── AppStateTests, AudioConverterTests, ConfigTests, ConfigChangeEffectsTests,
    ├── KeyMapTests, PostProcessingModeTests, PostProcessingPipelineSmokeTests,
    ├── ProcessHygieneTests, StringExtensionsTests, TextInserterTests, TextReplacerTests,
    ├── TranscriberTests.swift          # фильтры, скрипты, решения о языке файла
    ├── FileLanguageE2ETests.swift      # opt-in: реальный файл (VOICEINK_E2E_LANG_FILE)
    ├── BenchMetricsTests.swift         # метрики бенча (WER, пунктуация, изменённые слова)
    └── ModelBench/                     # opt-in model bench (scripts/model-bench.sh)

scripts/
├── pre-merge-check.sh                  # Валидация: swift build + swift test + release build
├── save.sh                             # git add -A + commit + push текущей ветки
├── release.sh                          # Публикация DMG + appcast + latest.json в gh-pages
├── preview-ui.sh                       # Быстрая итерация UI (UIPreview target)
├── upload-models.sh                    # Загрузка моделей в GitHub release models-v1
├── model-bench.sh                      # Model bench: кандидаты моделей/движков на реальной записи
└── sparkle-*.sh                        # EdDSA-ключи и подпись DMG для Sparkle

build-app.sh                            # Сборка: dev (.app) / release (.app + DMG, нотаризация)
VERSION                                 # Текущая версия (MAJOR.MINOR.PATCH) — единственный источник правды
CHANGELOG.md                            # История изменений (Keep a Changelog)
dmg_background.png                      # Фон DMG инсталлера
```

## .app бандл

```
VoiceInk.app/Contents/
├── Info.plist                          (LSUIElement=true, bundle ID, mic usage)
├── MacOS/
│   └── voiceink                        (~600 KB binary)
└── Resources/
    ├── whisper-server                  (ASR сервер)
    ├── llama-server                    (LLM сервер)
    ├── lib/                            (whisper dylibs, 2.8 MB)
    │   ├── libwhisper.1.dylib
    │   ├── libwhisper.coreml.dylib
    │   └── libggml*.dylib              (base, cpu, blas, metal — ggml 0.9.6)
    ├── lib-llama/                      (llama dylibs + backends, 12 MB)
    │   ├── libllama.0.dylib
    │   ├── libmtmd.0.dylib
    │   ├── libggml*.dylib              (base — ggml 0.9.11, отдельно от whisper!)
    │   ├── libggml-cpu-apple_m*.so     (CPU backends: M1, M2/M3, M4)
    │   ├── libggml-metal.so            (GPU backend)
    │   ├── libggml-blas.so             (BLAS backend)
    │   ├── libomp.dylib                (OpenMP для CPU backends)
    │   ├── libssl.3.dylib             (OpenSSL)
    │   └── libcrypto.3.dylib          (OpenSSL)
    └── models/
        ├── ggml-large-v3-turbo-q5_0.bin    (547 MB, whisper)
        ├── ggml-large-v3-turbo-encoder.mlmodelc/  (1.2 GB, CoreML)
        └── qwen2.5-3b.gguf                (1.8 GB, LLM)
```

Whisper и llama dylibs в раздельных директориях (ggml версии конфликтуют). Все dylibs используют @rpath — 0 абсолютных путей на /opt/homebrew. GGML_BACKEND_PATH указывает llama-server на lib-llama/.

Сборка: `./build-app.sh` — собирает в /tmp (обход iCloud xattr), перезаписывает homebrew пути на @rpath, подписывает ad-hoc, копирует в проект.

## Реализованные функции

- [x] Push-to-talk запись (Fn по умолчанию, или любая modifier+key комбинация)
- [x] ASR через whisper-server (модель в памяти, ~1.0-1.3s на запрос)
- [x] LLM пунктуация: bundled llama-server (primary) + Ollama (fallback)
- [x] Настройка «Продвинутая пунктуация (> 8 ГБ RAM)» — выключена по умолчанию на ≤ 8 GB
- [x] Вставка текста в любое приложение (Cmd+V, layout-aware)
- [x] Menu bar с анимированными иконками состояний
- [x] Окно настроек (горячая клавиша, launch at login, privacy toggle, punctuation toggle)
- [x] Hot reload настроек без перезапуска
- [x] Fn-only горячая клавиша с порогом 300ms (короткий тап → системная функция)
- [x] Защита от утечки символов (swallowUntilRelease)
- [x] Логирование с ротацией, опция маскирования текста
- [x] Warmup LLM при старте, unload при выходе
- [x] Auto-detect путей к whisper и модели (bundle-aware)
- [x] Пробел после вставки для продолжения ввода
- [x] Автоопределение языка (русский, английский)
- [x] .app бандл со всеми зависимостями (~3.5 GB), включая OpenSSL
- [x] Splash-окно при запуске с progress bar и вехами загрузки
- [x] Auto-retry CGEventTap (не требует перезапуска после выдачи Accessibility)
- [x] Нормализация акцентов (Whisper иногда добавляет диакритику к русскому)
- [x] LlamaClient robustness: проверка процесса, timeout error, fallback, stderr capture
- [x] Транскрипция аудио/видео файлов (mp3, wav, m4a, mp4, mov) через меню "Transcribe File…"
- [x] AudioConverter: AVFoundation конвертация в 16kHz WAV без ffmpeg зависимости
- [x] .dmg инсталлер с drag-to-Applications и фоновой стрелкой
- [x] First-run wizard: запрос Microphone + Accessibility с визуальным статусом
- [x] Dev/Prod разделение: VERSION файл, dev vs release сборки, версия в Info.plist
- [x] Версия в меню (VoiceInk vX.Y.ZZZ)
- [x] LLM пунктуация в файловой транскрипции (тот же пайплайн что и голосовая)
- [x] Git-flow: main/develop/feature branches, rebase + ff merge, worktrees для параллельных агентов
- [x] 60 юнит-тестов (KeyMap, AppState, Config, StringExtensions, AudioConverter, Transcriber) + pre-merge валидация
- [x] CHANGELOG.md (Keep a Changelog формат)
- [x] **Chunked транскрипция файлов** — 30с чанки с разрезом по тишине, стриминг
- [x] **Параллельный pipeline** — concurrency=2 ASR+LLM, 2.1× ускорение (9× → 19× RTF на 45 мин)
- [x] **Окно результата**: прогресс-бар, live elapsed+ETA, стат скорости, экспорт TXT/SRT/MD
- [x] **Фильтр галлюцинаций**: "Продолжение следует...", lone "you", subtitle credits, standalone removal
- [x] **Языковая защита**: язык файла лочится по уверенному консенсусу проб (≥2 согласных, p ≥ 0.8, тихие чанки пропускаются; до 0.5.018 — по одному первому чанку, и тихое начало давало `en`) → script-check на остальных → mismatch-чанк перепроверяется: Whisper уверен → оставляем, иначе re-transcribe с forced языком → drop если не помогло
- [x] **Отмена прогона**: закрытие окна результата или выбор нового файла останавливают идущую транскрипцию (0.5.018)
- [x] **CJK-фильтр**: strip китайских/японских/корейских символов для не-CJK языков
- [x] **LLM translation detection**: если LLM сменил скрипт текста — использовать raw (qwen нарушает "не переводить")
- [x] **Trim trailing silence**: обрезка хвостовой тишины в AudioRecorder
- [x] **Min recording 0.5s**: игнор случайных Fn-тапов
- [x] **Undo Dictation**: Cmd+Z удаляет последнюю вставку
- [x] **Раздельные тумблеры LLM**: диктовка (on) / файлы (off) — основано на quality-эксперименте

## Известные ограничения и баги

- **Смешанные языки:** Whisper определяет один язык на аудиофрагмент
- **Размер бандла:** ~3.5 GB из-за моделей
- **macOS permissions:** First-run wizard запрашивает Microphone + Accessibility автоматически
- **8 GB RAM:** Пунктуация (LLM) отключена по умолчанию

## Конфигурация

Файл: `~/.config/voiceink/config.json`

```json
{
  "whisperCliPath": "",
  "whisperServerPath": "/path/to/whisper-server",
  "whisperModelPath": "/path/to/ggml-large-v3-turbo-q5_0.bin",
  "llamaServerPath": "/path/to/llama-server",
  "llamaModelPath": "/path/to/qwen2.5-3b.gguf",
  "language": "auto",
  "hotkeyKeyCode": 63,
  "hotkeyModifiers": [],
  "ollamaEnabled": true,
  "ollamaModel": "qwen2.5:3b",
  "ollamaEndpoint": "http://localhost:11434",
  "launchAtLogin": false,
  "logTranscriptions": true,
  "punctuationEnabled": true
}
```

Все пути автоопределяются: bundle paths → системные пути. `punctuationEnabled` по умолчанию `true` на > 8 GB, `false` на ≤ 8 GB. Hotkey по умолчанию Fn (keyCode 63).

## Сборка и запуск

```bash
# Dev mode (локальная разработка)
swift build           # debug
swift run             # запуск (нужен Ollama)

# Production: .app бандл
./build-app.sh           # dev — только .app (~33 MB; модели качаются при первом запуске)
./build-app.sh release   # release — .app + VoiceInk-{VERSION}.dmg, подпись Developer ID + нотаризация
./scripts/release.sh     # публикация в gh-pages (DMG + appcast + latest.json)
open VoiceInk.app        # запуск

# Версия берётся из файла VERSION (MAJOR.MINOR.PATCH)
# Dev-сборка пишет "<VERSION>+dev" в Info.plist, release — версию из VERSION
```

## Тестирование

- `swift test` — 156 юнит-тестов + opt-in e2e `FileLanguageE2ETests` (реальный файл, `VOICEINK_E2E_LANG_FILE`)
- `./scripts/model-bench.sh` — model bench: кандидаты на замену моделей/движков на реальной записи через продовый путь (см. CLAUDE.md «Тестирование → Model bench»)
- `./scripts/pre-merge-check.sh` — build + test + release build (0 warnings)
- `TESTS.md` — 106 ручных тестов + smoke test из 7 проверок
- Тестировать на: dev (M3 Max 36GB), M4 24GB, M2 8GB

## Результаты тестирования LLM-моделей

| Модель | Размер | Русский | English | Скорость |
|--------|--------|---------|---------|----------|
| **qwen2.5:3b** (текущая) | 1.9 GB | Отлично | Отлично | 0.3-0.8s |
| qwen2.5:0.5b | 397 MB | Галлюцинации | OK | 0.2-10s |
| qwen3.5:2b | 2.7 GB | Отлично | Отлично | 0.6-0.9s |
| qwen3.5:0.8b | 1.0 GB | OK, но 11s | OK | 0.5-11s |

---

## Бэклог

### Фаза 1 — Завершена ✅
1. ~~Splash-окно при запуске~~ — done
2. ~~Auto-retry Accessibility permission~~ — done
3. ~~Настройка пунктуации для слабых машин~~ — done
4. ~~LlamaClient robustness~~ — done
5. ~~Транскрипция аудио/видео файлов~~ — done
6. ~~Dylib bundling: OpenSSL + homebrew path rewrite~~ — done

### Фаза 2 — Завершено
- ~~**2a. .dmg инсталлер**: drag-to-Applications~~ ✅
- ~~**2b. First-run wizard**: запрос Microphone + Accessibility с пояснениями~~ ✅
- ~~**2j. Dev/Prod разделение**: dev локальная, деплой только с подтверждением~~ ✅
- ~~**2k. Процесс разработки**: git-flow, тесты, коммит-конвенции, релизный процесс~~ ✅

### Фаза 3 — Раздать людям
1. **Notarization**: Apple Developer ID + notarize (без неё macOS блокирует запуск)
2. **Хостинг релизов**: GitHub Releases, манифест `latest.json` с SHA256
3. **License audit**: проверить лицензии всех встроенных компонентов (whisper.cpp, llama.cpp, ggml, qwen2.5 модель, OpenSSL, CoreML модели). Составить NOTICE.md / ACKNOWLEDGEMENTS со списком зависимостей, их лицензий и условий распространения. Убедиться что ничего не ограничивает коммерческое/массовое распространение
4. **Иконка приложения**: создать .icns для VoiceInk (видна в Dock, Finder, Login Items, Cmd+Tab). Сейчас показывает generic «exec» иконку
5. **Uninstall**: полная очистка — удалить модели (~3.5 GB из ~/Library/Application Support/VoiceInk/), конфиг (~/.config/voiceink/), LaunchAgent, логи. Кнопка в Settings или отдельный uninstall-скрипт
6. ~~**Install guide со скринами**~~ ✅ — `install.html` на GH Pages, 9 шагов покрывают весь macOS 15 (Sequoia) first-run flow: download → drag → **двойной Gatekeeper-блок** (Privacy & Security панель между ними) → Welcome wizard → Microphone + Accessibility permissions с детализированным sub-flow (4 скрина) → загрузка моделей 3.5ГБ → menu bar icon → test dictation (анимированный GIF состояний иконки). 11 скринов + 1 GIF (~6МБ total). Troubleshooting: 7 раскрывающихся блоков. Landing-page: ghost-button «Installation guide →» рядом с Download + жёлтый callout «First time installing?» для перехвата внимания. Шаблон в `scripts/release.sh` зеркально обновлён — будущие релизы автоматически. Live: https://gendalf-warden.github.io/voiceink/install.html

### Фаза 4 — Ежедневные улучшения
3. **Минимальная длина записи**: если < 0.5с — не отправлять на Whisper (случайное нажатие Fn)
4. **Отмена последней диктовки**: Cmd+Z — восстановить предыдущий clipboard
5. **Replacements: Cmd+V не работает в ячейках таблицы** — ячейка получает фокус, но paste из клипборда игнорируется. Нужен Edit menu или responder chain fix для NSTableView text field editor
   - *Дополнительно*: Export/Import словаря замен (JSON или CSV). Кнопки «Export…» / «Import…» в ReplacementsWindowController. Цель — сохранить пользовательский словарь перед полным Uninstall (Phase 3.5), а после переустановки загрузить обратно. Merge-on-import (дубликаты — поверх существующих или предложить выбор)

#### 4.X — Whisper Metal deadlock (приоритет: высокий)
Whisper-server залипает в `__ggml_metal_rsets_init_block_invoke` retry-loop в `libggml-metal.0.9.6.dylib` после ~150-180 `/inference` запросов подряд. Сервер живой, RSS ~700МБ, не падает — но Metal-thread держит inference-mutex навсегда, все новые запросы виснут на `std::mutex::lock`. Воспроизведено на **обеих машинах** (M3 Max 36ГБ, M-чип 8ГБ) — НЕ RAM-зависимо.

- **6. ✅ Watchdog (готово в 0.5.001)** — `Transcriber.sendInferenceWithWatchdog` ловит URL timeout/connection lost → `restartServer()` → retry один раз. Breaker на 10 рестартов. Применяется ко всем вызовам, не только low-RAM. Активирован для всех машин.
- **7. Proactive restart каждые N чанков** — рестартить whisper-server превентивно каждые 100-150 запросов, не дожидаясь deadlock. Цена: ~3с downtime каждые ~25 мин. Win: ноль ASR-фейлов, не нужны 60с таймауты на чанк → весь файл доедает чище. Реализация в `Transcriber`: счётчик `inferenceCount` инкрементится в `sendInference`, при достижении порога — `restartServer()`. Опционально настройка `proactiveRestartEvery` в Config.
- **8. Откатить `-nfa` или сделать opt-in** — флаг `-nfa` на ≤8ГБ добавлен из гипотезы про flash-attention. После анализа stack'а ggml-metal на 36ГБ deadlock происходит и БЕЗ FA — значит FA не корень. Опции: убрать совсем (вернуть default), сделать opt-in в Settings, или оставить как одну из защит для 8ГБ (профит ~10% RAM на VRAM). Решение по результатам теста watchdog'а.
- **9. Обновить bundled whisper.cpp/ggml до latest** — текущая ggml 0.9.6, whisper.cpp v1.8.3+156. Проверить changelog upstream на упоминание `ggml_metal_rsets` или связанных Metal-init фиксов. Это правильный долгосрочный фикс (а не обходные watchdog'и). Риски: 200+ коммитов в ggml, пересобрать `lib/` + `lib-llama/` в бандле, регрессировать всё. См. также Фаза 6 п.14.

#### 4.Y — LLM: переиспользовать префикс системного промпта (приоритет: НИЗКИЙ — см. приписку)
После фикса Metal (0.5.016) один чанк = 1.72с на M3 Max, из них **0.42с — prompt eval
343 токенов**, и `prompt_tokens_details.cached_tokens` в ответе всегда `0`. Системный
промпт (`PostProcessingMode.smartPrompt`, ~290 токенов) постоянен для всех чанков, но
переоценивается для каждого — на 215-чанковом файле это ~90с чистых потерь (~25% LLM-стадии).

Причина: llama-server раздаёт запросы по слотам (`n_parallel = auto = 4`), KV-кэш префикса
живёт в слоте, а слот на каждый запрос выбирается по LRU — общий префикс не переиспользуется
между чанками стабильно. Что попробовать:
- `--cache-reuse N` / prompt-cache флаги текущего llama-server (проверить `--help`, версия ggml 0.9.11)
- явный `"cache_prompt": true` в теле запроса `/v1/chat/completions` (`LlamaClient.process`)
- прибить `-np 2` к нашей реальной concurrency (`FileTranscriptionManager.concurrency = 2`),
  чтобы чанки стабильно попадали в те же два слота вместо ротации по четырём
Замерять по `cached_tokens` в ответе и `prompt eval time` в stderr — цель довести
prompt eval до ~50 токенов (только сам текст чанка).

**Приписка (0.5.017, после фикса Metal):** приоритет понижен. На прогоне Ч-3 (1:45, 210
чанков) LLM полностью прячется за ASR в пайплайне — критический путь теперь ASR
(~2.0 с/чанк против ~1.3 с/чанк, когда LLM был на CPU и не делил GPU). Сэкономленные
здесь ~25% времени LLM не дадут ничего по wall-clock, пока LLM короче ASR. Смысл
появится, только если ускорить ASR или если mode станет тяжелее (translate).

#### 4.Z — ASR теперь узкое место файловой транскрипции (приоритет: средний)
После 0.5.017 расклад на Ч-3 (6311 с аудио, 210 чанков, 438.9 с всего, 14.4x realtime):
ASR ~420 с, LLM полностью скрыт. ASR замедлился с 1.32-1.41 с/чанк до 1.92-2.08 с/чанк —
whisper и llama теперь оба на Metal и делят GPU. Куда копать:
- `concurrency` подобрать заново: 2 выбиралось, когда LLM был на CPU. Проверить 3 и 4 —
  и отдельно развести лимиты ASR и LLM (сейчас `asrSem` и `llmSem` оба = `concurrency`)
- proactive restart каждые 100 инференсов стоит ~4 с × 2 на файл — мелочь, но при
  обновлении ggml (Фаза 4.X п.9) проверить, нужен ли он ещё
- whisper `-t 8` при загруженном GPU может быть избыточным

### Фаза 5 — Качество транскрипции
6. ~~**Словарь замен**~~ ✅ — TextReplacer + ReplacementsWindowController с live search, edit-on-click, нативные ±  кнопки. Применяется после Whisper, до LLM. Меню: Replacements… (Cmd+R)
7. ~~**Режимы пост-обработки**~~ ✅ — `PostProcessingMode` enum (off/punctuation/grammar/list/translate). Отдельные режимы для диктовки и файлов. Submenu в menu bar + popups в Settings. Hallucination guards (3× length, script) skip для translate. Backward-compat: старый `punctuationEnabled` → `.punctuation`/`.off`
8. ~~**Режим перевода**~~ ✅ — `.translate` режим, target language picker в Settings (14 языков: en/ru/es/fr/de/it/pt/pl/uk/tr/zh/ja/ko/ar)
9. ~~**Smoke-тесты транскрипции (mock-уровень)**~~ ✅ — `PostProcessingPipeline` + `LLMProcessor` protocol + `MockLLMProcessor`. 28 unit-тестов: mode→prompt, length guard, script guard, fail-safe, legacy migration. **Манул**: WAV-based regression checklist (17 кейсов) в `TESTS.md §6.7` — нужны эталонные записи Димы
10. ~~**Продвинутая транскрипция файлов A+B+D**~~ ✅ — chunked pipeline + улучшенное окно + экспорт
   - *Осталось*: C. Batch & drag-drop — multiple file selection, drag на иконку, очередь с прогрессом
   - *Осталось*: авто-сохранение рядом с исходником (video.mp4 → video.srt)
11. **Эталонные WAV для smoke-тестов**: записать короткие WAV-фикстуры (RU/EN/mixed, цифры, англицизмы) и автоматизировать `scripts/smoke-test-modes.sh` — гонит whisper-server + LLM против всех 5 режимов, проверяет инварианты из `TESTS.md §6.7`
12. ~~**Testable lifecycle transitions**~~ ✅ — `ConfigChangeEffects` чистая структура, описывает side effects переходов конфига. AppDelegate.applyConfig ужался до диспатча 4 флагов. 14 transition-тестов (off→mode, mode→off, swap, LLM-already-running guard, hotkey, launch-at-login, translate-target no-op). Свежий 0.4b-dev баг теперь покрыт unit-тестом.
13. **Full AppCoordinator + LLMSupervisor protocol**: вынести из AppDelegate dictation/file pipelines в чистый класс с инжекцией зависимостей (`LLMSupervisor`, `AudioRecording`, `TranscriptionService`, `TextInsertion`). Открывает дорогу для headless integration-тестов на pipeline. ~3-4 часа, делать когда захочется покрыть recording→transcribe→LLM→insert end-to-end

### Фаза 6 — Продвинутые фичи
10. **Голосовые команды**: "новый абзац", "точка", "удали последнее слово"
11. **Непрерывная диктовка**: toggle-режим без удержания клавиши для длинных текстов
12. **Заменить Qwen2.5-3B на permissive-licensed модель** (блокер коммерческого распространения!): текущая модель под Qwen Research License — нельзя продавать или включать в коммерческие продукты. Кандидаты на тест:
    - **Qwen2.5-1.5B-Instruct** (Apache 2.0, ~1 GB) — приоритет 1, родственная архитектура
    - **Llama 3.2 3B** (Llama license, ~2 GB) — приоритет 1, хорошее покрытие русского
    - **Phi-3-mini-4k** (MIT, Microsoft, ~2.4 GB) — приоритет 2
    - **Qwen2.5-7B-Instruct** (Apache 2.0, ~4.5 GB) — приоритет 3, если 1.5B не хватит качества
    - **Gemma 2 2B** (Gemma terms, ~1.6 GB) — приоритет 4
    Метрики сравнения: качество пунктуации (на 15-мин эталонной транскрипции), скорость на чанк, размер бандла, RAM
    **Инструмент: `scripts/model-bench.sh`** (CLAUDE.md «Тестирование → Model bench»). Baseline 2026-12-04, M3 Max, первые 15 мин русской записи встречи: whisper large-v3-turbo-q5_0 — 16× realtime, 1.19 с/чанк p50, 0.9 ГБ RAM; qwen2.5-3b — **меняет 4.3–5.1% слов** (в основном выкидывает вводные «ну/как бы», иногда переставляет фразы), 1.07 с/чанк, 3.2 ГБ RAM, 0 откатов guard'ами. WER и F1 пунктуации — после ручной правки эталона
13. **Статистика диктовок**: счётчик слов за день/неделю/месяц
14. **Обновление whisper.cpp** (приоритет повышен — см. Фаза 4.X п.9): сейчас локально v1.8.3-156, upstream v1.8.4+. **Главный мотив сейчас — Metal deadlock в `ggml_metal_rsets_init`**, который воспроизводится на ВСЕХ Mac (8ГБ и 36ГБ) при длинных файлах. Также: UTF-8 fix для русского, VAD timing fix для SRT, perf gains. Риски: 200+ коммитов в ggml, пересобрать lib/ в бандле, регрессировать все режимы
15. **Встроенный видеообзор** (onboarding): короткое (30-60с) видео «как пользоваться» — Fn для диктовки, Replacements, Transcribe File. Показывать новым пользователям при первом запуске (после first-run wizard) или из меню Help… → Watch tutorial. Видео либо встроенное в бандл, либо стримится с GitHub Pages. Формат — экранкаст с озвучкой
16. **R&D: FluidAudio review** — https://github.com/FluidInference/FluidAudio. Изучить что это за продукт (предположительно Swift-нативная альтернатива whisper.cpp / VAD / audio pipeline). Оценить: можно ли заменить или дополнить наши компоненты — Transcriber (whisper-server), AudioRecorder (AVAudioEngine), AudioConverter, диаризацию. Метрики сравнения: качество ASR на русском, скорость на M-чипе, размер бандла, лицензия (важно — Qwen2.5 уже блокер коммерции, см. п.12), RAM. Возможные выгоды: убрать whisper.cpp dylib bundling + Metal deadlock проблемы (Фаза 4.X), уменьшить размер .app. Возможный вывод: «полностью избыточно/несовместимо» — тогда документировать решение и закрыть. ~2-3ч на оценку + benchmark
17. **R&D: Beingpax/VoiceInk review** — https://github.com/Beingpax/VoiceInk. **Важно**: совпадает по названию с нашим проектом — нужно понять чтó это (родительский проект из которого мы форкнули? независимый namesake? потенциальный конфликт по имени?). Изучить архитектуру, фичи, лицензию. Оценить: (a) есть ли там идеи/паттерны которые стоит позаимствовать, (b) есть ли причины переименовать наш проект во избежание путаницы, (c) можно ли как-то скоординироваться / контрибьютнуть upstream. Сравнить с нашим стэком: hotkey, ASR, post-processing, file transcription, Sparkle auto-update, replacements. Результат: либо список заимствований в наш бэклог, либо решение о переименовании, либо «нерелевантно». ~2-3ч
18. **R&D: новые модели для пост-обработки** — оценить применимость к VoiceInk:
    - **GPT OSS 20B 128k** (OpenAI open weights, ~12 ГБ Q4) — велик для типичных Mac, но есть Apache 2.0 license — кандидат на замену Qwen2.5 (см. п.12, блокер коммерции). На M-Pro/Max с 32+ ГБ может работать.
    - **GPT OSS Safeguard 20B** — модель с safety-фильтрами; неприменимо к нашему usecase (пунктуация диктовки, цензура не нужна).
    - **GPT OSS 120B 128k** — только для Mac Studio с 64+ ГБ или облачный inference. Не для типичного MacBook.
    - **Llama 4 Scout 17Bx16E 128k** — MoE архитектура, 17B активных параметров, 109B total. Слишком велика для локального бандла.
    - **Qwen3 32B 131k** — на порядок больше нашей Qwen2.5-3B. Может на M3 Max 36GB, но не для большинства машин.
    - **Llama 3.3 70B Versatile 128k** — облачный/server-class. Не для bundle.
    - **Llama 3.1 8B Instant 128k** — единственный реалистичный кандидат для локального бандла (~5 ГБ Q4, x2 от текущей Qwen2.5-3B). Llama license — допустимо для коммерции (см. п.12). Метрика — качество пунктуации на 15-мин русской эталонной транскрипции, скорость на чанк, RAM. **Приоритет: высокий** — закроет одновременно блокер лицензии и улучшит качество.
    Список похож на каталог Groq (128k context, "Instant" суффикс) — отдельно подумать о cloud-inference опции (противоречит «no cloud» позиции проекта, но возможно как opt-in для пользователей которые согласны на трейдофф). ~3-4ч на оценку Llama 3.1 8B локально
19. **Диаризация спикеров (speaker labels) + редактирование меток**: при транскрипции определять кто говорит, размечать сегменты метками спикеров («Спикер 1», «Спикер 2»…) и дать UI для переименования/правки меток (например «Спикер 1» → «Анна»). Применимо в первую очередь к **файловой транскрипции** (встречи, интервью, подкасты) — диктовка обычно одноголосая. Три части:
    - **Детекция**: whisper.cpp сам не делает диаризацию — нужен отдельный шаг (VAD → speaker embeddings → кластеризация), результат сливается с whisper-сегментами по таймштампам. Кандидаты реализации: **FluidAudio** (Swift-нативная диаризация, см. п.16 — оценить вместе) или pyannote-подобный пайплайн. Учесть лицензию (тема коммерческого блокера, ср. п.12) и размер/RAM модели эмбеддингов.
    - **Разметка**: расширить `FileTranscriptionManager` пайплайн — сегменты с `speaker` полем; формат вывода с префиксами спикеров (как в SRT/диалоге).
    - **Редактирование меток**: UI в `TranscriptionResultWindowController` — список обнаруженных спикеров с инлайн-переименованием, замена применяется ко всем сегментам спикера. Опционально — переназначение отдельного сегмента другому спикеру.
    Зависит от per-segment таймштампов (whisper verbose_json уже их даёт). ~оценить после R&D FluidAudio (п.16)

### Фаза 7 — Auto-updater (когда будут пользователи)
14. **Разделение на компоненты**: бинарник, dylibs, модели — каждый со своей версией
15. ~~**Первая установка**: скачивает все компоненты (~3.5 GB) с прогрессом~~ ✅ — ModelManager + ModelDownloadWindowController
16. ~~**Check for updates**~~ ✅ — Sparkle 2.x в 0.5.001. Меню «Check for Updates…», ручная проверка, ed25519-подписанные апдейты. См. CLAUDE.md → Auto-update.
17. ~~**Auto-updater**~~ ✅ — Sparkle с EdDSA-подписями скачивает + ставит новый .app, модели в `~/Library/Application Support/` не трогает (там их Sparkle не видит). При бампе `modelsTag` ModelManager на следующем запуске сам триггернёт переcкачивание моделей.
18. **Авто-обновление при запуске**: скачать, заменить, перезапустить, прогресс в splash
19. **Fallback**: если обновление не удалось — работает на текущей версии

## Принятые решения

1. **whisper-server** как subprocess — модель в памяти, HTTP API
2. **Push-to-talk** — удерживаешь клавишу = запись, отпустил = обработка
3. **qwen2.5:3b** для пунктуации — лучший баланс качества/скорости
4. **generate API** для Ollama, **chat/completions** для llama-server
5. **Fn по умолчанию** — 300ms порог отделяет системный тап от записи
6. **Trailing space** — пробел после вставки
7. **Bundle-aware paths** — Bundle.main.resourcePath первый приоритет
8. **Сборка в /tmp** — обход iCloud Drive xattr
9. **Auto-retry CGEventTap** — каждые 2с без перезапуска
10. **Punctuation toggle** — на ≤ 8 GB LLM выключен по умолчанию
11. **AVFoundation для конвертации** — без ffmpeg, поддержка mp3/wav/m4a/mp4/mov
12. **Полный dylib bundling** — включая OpenSSL, все homebrew пути перезаписаны на @rpath
13. **Раздельные lib директории** — whisper (lib/) и llama (lib-llama/) из-за конфликта версий ggml
14. **GGML_BACKEND_PATH** — env variable для llama-server, указывает на бандлённые .so плагины
15. **Файловая транскрипция с LLM** — тот же пайплайн что и голосовая диктовка
16. **DMG инсталлер** — create-dmg, фон 600x400 1x с drag-стрелкой, сборка в /tmp
17. **First-run wizard** — проверяет реальный статус permissions (не флаг в конфиге), floating окно, polling каждые 1.5с
18. **VERSION файл** — нотация `MAJOR.MINOR.PATCH` (трёхзначный патч с лидирующими нулями, например `0.5.001`). PATCH бампится на любой фикс; MINOR — только при крупной новой функциональности по согласованию. Dev-сборка → суффикс `+dev` в Info.plist; release → версия из файла. До 0.5.001 использовалась нотация `0.Xb` (бета)
19. **Версия в меню** — CFBundleShortVersionString из Info.plist, fallback "dev"
20. **Git-flow** — main (релизы) → develop (интеграция) → feature/* (агенты), rebase + ff merge
21. **TDD** — XCTest target, юнит-тесты для чистой логики, pre-merge валидация обязательна
22. **Worktrees** — параллельные агенты в /tmp/voiceink-<name>, изоляция файлов и .build кэша
23. **Диктовка как нативная функция ОС** — приложение ведёт себя как встроенная функция macOS: пользователь диктует законченными предложениями, текст вставляется в любое активное поле. Не ассистент, не чат-бот — просто голос → текст
