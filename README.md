# PSX tracker

A Discord bot that gives each user a private webhook channel, plus `notifier.lua`, which reports
huge pets, the merchant, a full inventory, disconnects and a heartbeat to that channel.

## Setup

1. Create a bot at https://discord.com/developers/applications and copy its token.
2. Invite it with the scopes `bot` and `applications.commands` and the permissions View Channels,
   Manage Channels, Manage Webhooks, Send Messages, Read Message History and Embed Links.
3. Copy your server ID (Developer Mode, then right-click the server).
4. With Python 3.10 or newer, in PowerShell:

```
py -m venv .venv
.\.venv\Scripts\pip install -r requirements.txt
$env:DISCORD_TOKEN="your token"
$env:GUILD_ID="your server id"
$env:NOTIFIER_URL="raw link of notifier.lua"
.\.venv\Scripts\python bot.py
```

5. Type `/setup` in your server and run the lines it gives you in your executor.

Never commit your bot token or a webhook link.
