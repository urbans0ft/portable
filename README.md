# portable

A PowerShell script that downloads, extracts and links the latest versions of
portable Windows applications.

Each app gets a junction with a fixed name, e.g. `ffmpeg`, which always points to
the latest version. Paths to your apps therefore stay the same after an update.

## Requirements

- Windows
- [PowerShell](https://github.com/PowerShell/PowerShell) 7.6 or newer

## Usage

```powershell
git clone https://github.com/urbans0ft/portable.git
cd portable
```

Install or update all apps listed in [portable.json](portable.json):

```powershell
.\portable.ps1
```

Install or update only some of them:

```powershell
.\portable.ps1 -AppName ffmpeg, KeePassXC
```

Install to another directory:

```powershell
.\portable.ps1 -InstallRoot D:\Apps
```

Download and extract again, e.g. to repair an installation:

```powershell
.\portable.ps1 -AppName ffmpeg -Force
```

| Parameter      | Description                                                         | Default              |
| -------------- | ------------------------------------------------------------------- | -------------------- |
| `-AppName`     | One or more app names from `portable.json`, supports tab completion | All apps             |
| `-InstallRoot` | Directory to install to, created if missing                         | The script directory |
| `-Force`       | Download and extract even if the version is already installed       | Off                  |

## Files

Everything is placed in the install root:

```text
D:\Apps
├── .portable-state.json      installed versions
├── ffmpeg                    junction to the latest version
├── ffmpeg-<version>          extracted folder
└── ffmpeg-<version>.zip      downloaded archive
```

Some apps, e.g. `copilot-cli`, use the same archive name for every release. The first
installed version keeps that name, later ones get the release tag appended:
`copilot-win32-x64`, `copilot-win32-x64-v1.0.130`.

Older versions are kept. To free up space you can delete:

- **Archives:** They aren't downloaded again as long as the extracted folder exists.
- **Extracted folders of older versions:** Keep the one the junction points to.

Keep `.portable-state.json`. Without it, deleted archives of installed versions are
downloaded once more, and outdated versions of apps like `copilot-cli` are taken for
the latest one.

> [!NOTE]
> Every version has its own folder. Settings which an app stores in its program
> folder aren't carried over to a new version.

## Adding an app

Add an entry to [portable.json](portable.json):

```json
{
    "name": "KeePassXC",
    "provider": "github",
    "url": "https://api.github.com/repos/keepassxreboot/keepassxc/releases/latest",
    "match": "^.*x64\\.zip$",
    "expandHere": true,
    "destination": "KeePassXC"
}
```

| Field         | Description                                                                    |
| ------------- | ------------------------------------------------------------------------------ |
| `name`        | Name used for `-AppName`                                                       |
| `provider`    | `github`, `gitlab` or `sqlite`                                                 |
| `url`         | URL to get the latest release from                                             |
| `match`       | Regular expression to select the archive; you're asked if several files match  |
| `expandHere`  | Optional: `true` if the archive contains a single root folder, default `false` |
| `destination` | Name of the junction in the install root                                       |

Only ZIP archives are supported so far, see
[#1](https://github.com/urbans0ft/portable/issues/1). The `sqlite` provider only works
with the [SQLite download page](https://www.sqlite.org/download.html).

The file is validated against [portable.schema.json](portable.schema.json) on every run.

## Tests

The tests need [Pester](https://pester.dev) and don't download anything:

```powershell
Invoke-Pester .\portable.Tests.ps1
```
