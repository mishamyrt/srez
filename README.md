<p align="center">
    <img src="./Assets/AppIcon@2x.png" width="128px" />
</p>

<h1 align="center">Srez</h1>

<p align="center">
  <a href="https://github.com/mishamyrt/srez/actions/workflows/build.yml">
      <img src="https://github.com/mishamyrt/srez/actions/workflows/build.yml/badge.svg" />
  </a>
  <a href="https://github.com/mishamyrt/srez/releases/latest">
    <img src="https://img.shields.io/github/v/tag/mishamyrt/srez?label=version"
  </a>
</p>

Srez расшифровывает записи встреч на Mac с Apple Silicon и macOS 26 или новее. По расшифровке приложение готовит конспект в Markdown с решениями, задачами и открытыми вопросами.

Srez распознаёт русскую и английскую речь на Mac с помощью [GigaAM v4](https://huggingface.co/ai-sage/GigaAM-v4). При первой расшифровке приложение скачивает модель (486 МБ). Дальше распознавание работает без интернета. Для подготовки конспекта нужен установленный и авторизованный Codex CLI.

## Установка

```sh
brew install --cask mishamyrt/tap/srez
```
