@{
    # Ключ Tailscale: Settings -> Keys -> Generate auth key
    # (Reusable: Yes, Ephemeral: No, Pre-approved)
    TailscaleAuthKey = ''

    # Необязательно: имя ПК в tailnet. Пусто = имя компьютера.
    Hostname         = ''

    # Только для клиента: адрес RustDesk-сервера (Tailscale IP, LAN IP или DNS).
    # Для режима Server определяется автоматически.
    RendezvousServer = ''

    # Только для клиента: публичный ключ сервера из result.txt (id_ed25519.pub).
    RustDeskKey      = ''
}
