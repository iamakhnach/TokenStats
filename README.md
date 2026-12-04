# TokenStats

Нативная утилита macOS и Windows для локальной статистики токенов и сравнения подписок с эквивалентом API.

Последняя версия для Apple Silicon и Intel находится в [GitHub Releases](https://github.com/iamakhnach/TokenStats/releases). Распакуйте ZIP и откройте TokenStats.app. Значок приложения появляется в строке меню.

## Windows

Распакуйте архив для своего процессора и запустите `TokenStats.exe`. .NET включён в архив. Значок остаётся в трее после закрытия окна. Приложение хранит статистику в `%LOCALAPPDATA%\TokenStats`.

В первой сборке Windows доступны история Codex, Claude Code и OpenCode, оценка API по встроенному каталогу, подписки в USD, сравнение за период, фильтр, экспорт и резервная копия. Сжатые журналы Codex требуют `zstd` в PATH.

## Локальные модели

Выберите импорт Ollama или LM Studio в меню приложения и укажите сохранённые завершённые ответы JSON, JSONL или NDJSON. Для Ollama используйте нативный ответ `/api/chat` или `/api/generate`. Для LM Studio используйте OpenAI-совместимый ответ с объектом `usage`. Можно импортировать один объект, массив объектов или по одному объекту на строку. Сохраняются идентификатор модели, дата и счётчики токенов. Локальные токены выделены отдельно и не входят в оценку облачных затрат.

## Обновления macOS

В строке меню откройте **Настройки → Настройки обновлений приложения**. Проверка может быть автоматической или ручной. Для приватного репозитория понадобится GitHub CLI, авторизованный на аккаунте с доступом к релизу. Публичные релизы доступны напрямую по HTTPS. При скачивании приложение сверяет SHA-256 архива. Для установки распакуйте ZIP, закройте текущую версию и замените приложение.

## Сборка и проверки

```sh
swift build -c release
.build/release/tokenstats-check
python3 Tests/Import/check.py .build/release/tokenstats-import
python3 Tests/Finance/check.py .build/release/tokenstats-finance .build/release/tokenstats-import
scripts/package-macos.sh
```

Проверки и сборка Windows с .NET 10 SDK:

```powershell
dotnet run -c Release --project Windows/TokenStats.Checks
dotnet publish Windows/TokenStats.Windows -c Release -r win-x64 --self-contained true
dotnet publish Windows/TokenStats.Windows -c Release -r win-arm64 --self-contained true
```

Прогресс, остаток первоначального ТЗ и форматы источников описаны в [PROGRESS.md](PROGRESS.md), [TASKS.md](TASKS.md) и [ARCHITECTURE.md](ARCHITECTURE.md).
