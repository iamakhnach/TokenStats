# TokenStats

Нативная утилита macOS для локальной статистики токенов и сравнения подписок с эквивалентом API.

Последняя версия для Apple Silicon и Intel находится в [GitHub Releases](https://github.com/iamakhnach/TokenStats/releases). Распакуйте ZIP и откройте TokenStats.app. Значок приложения появляется в строке меню.

## Обновления

В строке меню откройте **Настройки → Настройки обновлений приложения**. Проверка может быть автоматической или ручной. Для приватного репозитория понадобится GitHub CLI, авторизованный на аккаунте с доступом к релизу. Публичные релизы доступны напрямую по HTTPS. При скачивании приложение сверяет SHA-256 архива. Для установки распакуйте ZIP, закройте текущую версию и замените приложение.

## Сборка и проверки

```sh
swift build -c release
.build/release/tokenstats-check
python3 Tests/Import/check.py .build/release/tokenstats-import
python3 Tests/Finance/check.py .build/release/tokenstats-finance .build/release/tokenstats-import
scripts/package-macos.sh
```

Прогресс, остаток первоначального ТЗ и форматы источников описаны в [PROGRESS.md](PROGRESS.md), [TASKS.md](TASKS.md) и [ARCHITECTURE.md](ARCHITECTURE.md).
