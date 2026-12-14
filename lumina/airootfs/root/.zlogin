# Lumina Server Live Environment login hook (zsh)
if [ -x ~/.automated_script.sh ]; then
    ~/.automated_script.sh
fi

if [[ "$(tty)" == "/dev/tty1" ]]; then
    clear
    echo "========================================================="
    echo "   Welcome to Lumina Server Live Environment"
    echo "========================================================="
    echo ""
    echo "  To start the system installation, run:"
    echo "    /root/lumina-install.sh"
    echo ""
    echo "========================================================="
fi
