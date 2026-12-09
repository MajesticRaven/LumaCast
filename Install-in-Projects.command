#!/bin/bash
set -euo pipefail
source_dir="$(cd "$(dirname "$0")" && pwd -P)"
target_dir="$HOME/Projects/LumaCast"
if [[ -d "$target_dir" && "$source_dir" -ef "$target_dir" ]]; then
    /usr/bin/open "$target_dir/LumaCast.xcodeproj"
    exit
fi
if [[ -e "$target_dir" || -L "$target_dir" ]]; then
    echo "Папка $target_dir уже существует. Можно открыть LumaCast.xcodeproj из распакованной папки."
    exit 1
fi
[[ -f "$source_dir/LumaCast.xcodeproj/project.pbxproj" ]] || { echo "Поместите скрипт в папку с проектом LumaCast."; exit 1; }
mkdir -p "$HOME/Projects"
mkdir "$target_dir"
if ! /usr/bin/ditto "$source_dir" "$target_dir"; then
    echo "Не удалось скопировать проект целиком в $target_dir."
    exit 1
fi
echo "Проект скопирован в $target_dir."
/usr/bin/open "$target_dir/LumaCast.xcodeproj"
