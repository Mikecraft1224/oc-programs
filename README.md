# oc-programs

OpenComputers programs for GregTech: New Horizons, installed and kept up to date in-game with **ghpm**, a small pacman-style package manager.

## Requirements

- A computer with OpenOS installed on a hard drive
- An Internet Card

## Installation

Run this on the computer:

```
mkdir /usr/bin
wget -f https://raw.githubusercontent.com/Mikecraft1224/oc-programs/main/ghpm.lua /usr/bin/ghpm.lua
ghpm -Sy ghpm
```

Then install whatever you need, for example:

```
ghpm -S prio
```

## Usage

```
ghpm -Syu              update everything
ghpm -S <pkg>...       install packages
ghpm -Ss [query]       search available packages
ghpm -Si <pkg>         show package details
ghpm -Rs <pkg>         remove a package
ghpm -Q                list installed packages
ghpm -h                full help
```

You are asked to confirm before anything is installed or removed. Add `--noconfirm` to skip the prompt.

## Packages

| Package      | Description |
|--------------|-------------|
| `ghpm`       | The package manager itself |
| `names`      | Give components names instead of using addresses: run `label <name>`, then place the adapter |
| `prio`       | Turns on a redstone output for the highest-priority circuit that has items or fluids waiting. Edit the list and watch it live with `prio`; run `prio autostart on` to start it on boot |

## Notes

- Your settings live in `/etc` and are never overwritten by updates.
- If an update doesn't show up right after it's released, wait a few minutes and run `ghpm -Syu` again.