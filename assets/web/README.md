`tools/fetch_web.sh` puts `smabo-web.zip` here: the smabo-web build named in
`web.lock`. The zip is not committed. The app serves its files on the server's
port (`http://<phone>:9090/`); without it the server serves the WebSocket only.
