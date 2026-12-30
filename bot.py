"""Private webhook channel per user, plus an offline alert when an account's heartbeat stops."""
import asyncio
import json
import os
import sys
import time
from pathlib import Path

import discord
from discord import app_commands
from discord.ext import tasks

TOKEN = os.environ.get("DISCORD_TOKEN", "").strip()
GUILD_ID = os.environ.get("GUILD_ID", "").strip()
if not TOKEN or not GUILD_ID.isdigit():
    sys.exit("Set DISCORD_TOKEN and GUILD_ID (numbers only) before starting the bot.")
GUILD = discord.Object(id=int(GUILD_ID))
NOTIFIER_URL = os.environ.get("NOTIFIER_URL", "").strip()  # raw link to notifier.lua
DB_FILE = Path(__file__).with_name("users.json")
CATEGORY = "trackers"
OFFLINE_AFTER = 200  # seconds; the script beats every 60

users: dict[str, dict] = json.loads(DB_FILE.read_text(encoding="utf-8")) if DB_FILE.exists() else {}
# status message id -> (webhook id, channel id, time). One entry per account, so several accounts can
# share a channel. Memory only, so a bot restart raises no false alerts.
last_beat: dict[int, tuple[int, int, float]] = {}
lock = asyncio.Lock()


def save() -> None:
    tmp = DB_FILE.with_suffix(".tmp")
    tmp.write_text(json.dumps(users, indent=2), encoding="utf-8")
    tmp.replace(DB_FILE)


def record_beat(webhook_id: int, channel_id: int, message_id: int) -> None:
    for record in users.values():
        if record["webhook"] == webhook_id and record["channel"] == channel_id:
            last_beat[message_id] = (webhook_id, channel_id, time.monotonic())


def pop_stale(now: float) -> list[tuple[int, int, int]]:
    """Removes and returns (message id, webhook id, channel id) of accounts that went quiet."""
    stale = [(message, hook, channel) for message, (hook, channel, seen) in last_beat.items()
             if now - seen >= OFFLINE_AFTER]
    for message, _, _ in stale:
        del last_beat[message]
    return stale


async def category_with_room(guild: discord.Guild) -> discord.CategoryChannel:
    index = 1
    while True:
        name = f"{CATEGORY}-{index}"
        category = discord.utils.get(guild.categories, name=name)
        if category is None:
            hidden = {guild.default_role: discord.PermissionOverwrite(view_channel=False),
                      guild.me: discord.PermissionOverwrite(view_channel=True)}
            return await guild.create_category(name, overwrites=hidden)
        if len(category.channels) < 50:  # Discord's per-category limit
            return category
        index += 1


def instructions(user_id: int, url: str) -> str:
    lines = [f'getgenv().PSX_WEBHOOK = "{url}"', f'getgenv().PSX_DISCORD_ID = "{user_id}"']
    if NOTIFIER_URL:
        lines.append(f'loadstring(game:HttpGet("{NOTIFIER_URL}"))()')
    else:
        lines.append("-- paste the whole of notifier.lua below these two lines")
    return "Keep this secret, anyone with the link can post in your channel.\n```lua\n" + "\n".join(lines) + "\n```"


class Bot(discord.Client):
    def __init__(self) -> None:
        super().__init__(intents=discord.Intents(guilds=True, guild_messages=True))
        self.tree = app_commands.CommandTree(self)

    async def setup_hook(self) -> None:
        self.tree.copy_global_to(guild=GUILD)
        await self.tree.sync(guild=GUILD)
        watch_heartbeats.start()

    async def on_ready(self) -> None:
        print(f"Logged in as {self.user}. Type /setup in your server.")

    async def on_raw_message_edit(self, payload: discord.RawMessageUpdateEvent) -> None:
        webhook_id = payload.data.get("webhook_id")
        if webhook_id:
            record_beat(int(webhook_id), payload.channel_id, payload.message_id)


bot = Bot()


@bot.tree.command(description="Create your private tracker channel")
@app_commands.guild_only()
async def setup(interaction: discord.Interaction) -> None:
    await interaction.response.defer(ephemeral=True, thinking=True)
    guild, member = interaction.guild, interaction.user
    try:
        async with lock:
            record = users.get(str(member.id))
            channel = guild.get_channel(record["channel"]) if record else None
            if channel is None:
                overwrites = {
                    guild.default_role: discord.PermissionOverwrite(view_channel=False),
                    member: discord.PermissionOverwrite(view_channel=True, send_messages=False,
                                                        read_message_history=True),
                    guild.me: discord.PermissionOverwrite(view_channel=True, send_messages=True,
                                                          manage_webhooks=True),
                }
                channel = await guild.create_text_channel(
                    f"tracker-{member.name}", category=await category_with_room(guild), overwrites=overwrites)
            hooks = await channel.webhooks()
            hook = next((h for h in hooks if h.user and h.user.id == bot.user.id), None)
            if hook is None:
                hook = await channel.create_webhook(name="PSX Tracker")
            users[str(member.id)] = {"channel": channel.id, "webhook": hook.id}
            save()
    except discord.HTTPException as error:
        await interaction.followup.send(f"Discord refused: {error}. Check the bot's permissions.", ephemeral=True)
        return
    await interaction.followup.send(f"{channel.mention}\n" + instructions(member.id, hook.url), ephemeral=True)


@bot.tree.command(description="Replace your webhook if it leaked")
@app_commands.guild_only()
async def newwebhook(interaction: discord.Interaction) -> None:
    await interaction.response.defer(ephemeral=True, thinking=True)
    try:
        async with lock:
            record = users.get(str(interaction.user.id))
            channel = interaction.guild.get_channel(record["channel"]) if record else None
            if channel is None:
                await interaction.followup.send("Run /setup first.", ephemeral=True)
                return
            for old in await channel.webhooks():
                await old.delete()
            hook = await channel.create_webhook(name="PSX Tracker")
            for message, (webhook_id, _, _) in list(last_beat.items()):
                if webhook_id == record["webhook"]:
                    del last_beat[message]
            record["webhook"] = hook.id
            save()
    except discord.HTTPException as error:
        await interaction.followup.send(f"Discord refused: {error}. Check the bot's permissions.", ephemeral=True)
        return
    await interaction.followup.send(instructions(interaction.user.id, hook.url), ephemeral=True)


@tasks.loop(seconds=30)
async def watch_heartbeats() -> None:
    for message_id, webhook_id, channel_id in pop_stale(time.monotonic()):
        user_id = next((u for u, r in users.items() if r["webhook"] == webhook_id), None)
        channel = bot.get_channel(channel_id)
        if user_id is None or channel is None:
            continue
        link = f"https://discord.com/channels/{GUILD_ID}/{channel_id}/{message_id}"
        try:
            await channel.send(
                f"<@{user_id}> 🔴 No heartbeat: the game closed, crashed or lost connection.\nAccount: {link}",
                allowed_mentions=discord.AllowedMentions(users=True))
        except discord.HTTPException as error:
            print(f"alert failed for {user_id}: {error}")


@watch_heartbeats.before_loop
async def before_watch() -> None:
    await bot.wait_until_ready()


if __name__ == "__main__":
    bot.run(TOKEN)
