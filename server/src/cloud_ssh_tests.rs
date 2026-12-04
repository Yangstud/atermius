use super::*;
use crate::cloud_tests::{Account, World};
use axum::http::Method;
use futures_util::{SinkExt, StreamExt};
use tokio_tungstenite::{connect_async, tungstenite::Message as WsMessage};
use uuid::Uuid;

type Ws =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

#[cfg(unix)]
#[tokio::test]
#[ignore = "requires an installed OpenSSH sshd and an isolated local SSH fixture"]
async fn cloud_ssh_openssh_interoperability() {
    use std::{
        fs,
        os::unix::fs::PermissionsExt,
        process::{Child, Command, Stdio},
    };
    struct Fixture {
        child: Child,
        root: std::path::PathBuf,
    }
    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = self.child.kill();
            let _ = self.child.wait();
            let _ = fs::remove_dir_all(&self.root);
        }
    }
    let root = std::env::temp_dir().join(format!("atermius-cloud-openssh-{}", Uuid::new_v4()));
    fs::create_dir(&root).unwrap();
    fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
    let private = include_str!("../tests/fixtures/fcm_test_private.pem");
    let key_file = root.join("fixture-key");
    fs::write(&key_file, private).unwrap();
    fs::set_permissions(&key_file, fs::Permissions::from_mode(0o600)).unwrap();
    let public = Command::new("ssh-keygen")
        .args(["-y", "-f"])
        .arg(&key_file)
        .output()
        .unwrap();
    assert!(public.status.success());
    let authorized = root.join("authorized_keys");
    fs::write(&authorized, public.stdout).unwrap();
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap();
    drop(listener);
    let config = root.join("sshd_config");
    fs::write(&config, format!(
        "Port {}\nListenAddress 127.0.0.1\nHostKey {}\nPidFile {}\nAuthorizedKeysFile {}\nStrictModes no\nUsePAM no\nPermitRootLogin prohibit-password\nPasswordAuthentication no\nKbdInteractiveAuthentication no\nPrintMotd no\nPrintLastLog no\nAllowTcpForwarding no\nX11Forwarding no\nForceCommand /bin/sh\nLogLevel ERROR\n",
        addr.port(), key_file.display(), root.join("sshd.pid").display(), authorized.display(),
    )).unwrap();
    let stderr = fs::File::create(root.join("sshd.log")).unwrap();
    let child = Command::new("/usr/sbin/sshd")
        .args(["-D", "-e", "-f"])
        .arg(&config)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(stderr)
        .spawn()
        .unwrap();
    let fixture = Fixture { child, root };
    timeout(Duration::from_secs(5), async {
        while tokio::net::TcpStream::connect(addr).await.is_err() {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    })
    .await
    .expect("isolated OpenSSH listener did not start");
    let user = Command::new("id").arg("-un").output().unwrap();
    let key = russh::keys::decode_secret_key(private, None).unwrap();
    let req = StartRequest {
        session_id: Uuid::new_v4().to_string(),
        host_id: Uuid::new_v4().to_string(),
        host_name: "isolated OpenSSH".into(),
        window_name: "interop".into(),
        target_host: addr.ip().to_string(),
        target_port: addr.port(),
        username: String::from_utf8(user.stdout).unwrap().trim().to_owned(),
        fingerprint: key
            .public_key()
            .fingerprint(russh::keys::HashAlg::Sha256)
            .to_string(),
        password: None,
        private_key: Some(private.to_owned()),
        passphrase: None,
        columns: 80,
        rows: 24,
    };
    let (ssh, mut channel) = timeout(Duration::from_secs(8), open_ssh(&req, addr.ip()))
        .await
        .unwrap()
        .expect("authenticated OpenSSH must accept PTY and shell requests");
    channel
        .data_bytes(b"printf '__OPENSSH_%s__\\n' 'READY'\r".to_vec())
        .await
        .unwrap();
    timeout(Duration::from_secs(5), async {
        let mut output = Vec::new();
        loop {
            match channel.wait().await {
                Some(ChannelMsg::Data { data }) => output.extend_from_slice(&data),
                Some(ChannelMsg::Close | ChannelMsg::Eof) | None => {
                    panic!("OpenSSH PTY closed early")
                }
                _ => {}
            }
            if String::from_utf8_lossy(&output).contains("__OPENSSH_READY__") {
                break;
            }
        }
    })
    .await
    .expect("OpenSSH shell did not execute the command");
    ssh.disconnect(russh::Disconnect::ByApplication, "", "en")
        .await
        .unwrap();
    drop(fixture);
}

fn room(
    world: &World,
    account: &Account,
    vault: &str,
    host: &str,
) -> (Arc<Room>, mpsc::Receiver<Command>) {
    let (commands, rx) = mpsc::channel(64);
    let room = Arc::new(Room {
        id: Uuid::new_v4().to_string(),
        user_id: account.user_id.clone(),
        vault_id: vault.to_owned(),
        host_id: host.to_owned(),
        host_name: "test host".into(),
        window_name: "window".into(),
        created_at: crate::now_rfc3339(),
        screen: Mutex::new(Screen {
            parser: vt100::Parser::new(24, 80, 100),
            pending: PendingSequence::default(),
            running: true,
            sequence: 0,
        }),
        events: broadcast::channel(256).0,
        commands,
        stop: watch::channel(false).0,
        attachments: Arc::new(Semaphore::new(8)),
        peers: Mutex::new(Vec::new()),
    });
    world
        .state
        .cloud_ssh
        .rooms
        .lock()
        .unwrap()
        .insert(room.id.clone(), room.clone());
    (room, rx)
}
async fn next(ws: &mut Ws) -> Value {
    timeout(Duration::from_secs(3), async {
        loop {
            match ws.next().await.unwrap().unwrap() {
                WsMessage::Text(text) => return serde_json::from_str(&text).unwrap(),
                WsMessage::Ping(data) => {
                    ws.send(WsMessage::Pong(data)).await.unwrap();
                }
                other => panic!("unexpected message: {other:?}"),
            }
        }
    })
    .await
    .unwrap()
}
async fn attach(
    world: &World,
    account: &Account,
    vault: &str,
    room: &Room,
    addr: SocketAddr,
) -> Ws {
    let (status, value) = world
        .bearer(
            account,
            Method::POST,
            &format!("/api/v1/vaults/{vault}/cloud-ssh/{}/ticket", room.id),
            Some(json!({})),
        )
        .await;
    assert_eq!(status, StatusCode::OK, "{value}");
    let (mut ws, _) = connect_async(format!("ws://{addr}/cloud-ssh/v1/connect"))
        .await
        .unwrap();
    ws.send(WsMessage::Text(
        value["ticket"].as_str().unwrap().to_owned().into(),
    ))
    .await
    .unwrap();
    ws
}
#[tokio::test]
async fn cloud_ssh_detach_rejoin_sync_windows_and_explicit_end() {
    let world = World::with(|c| c.cloud_ssh_enabled = true).await;
    let owner = world.account("cloud-ssh-owner@example.test").await;
    let other = world.account("cloud-ssh-other@example.test").await;
    let vault = world.vault(&owner, &[(&other, "editor")]).await;
    let (host, _) = world.host(&vault).await;
    let (one, mut commands) = room(&world, &owner, &vault, &host);
    let (two, _commands_two) = room(&world, &owner, &vault, &host);
    let app = crate::router(world.state.clone()).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let task = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    let mut a = attach(&world, &owner, &vault, &one, addr).await;
    assert_eq!(next(&mut a).await["type"], "snapshot");
    let mut b = attach(&world, &owner, &vault, &one, addr).await;
    assert_eq!(next(&mut b).await["type"], "snapshot");
    one.publish(b"hello\r\n");
    let first = next(&mut a).await;
    assert_eq!(first, next(&mut b).await);
    assert_eq!(
        STANDARD.decode(first["data"].as_str().unwrap()).unwrap(),
        b"hello\r\n"
    );
    b.send(WsMessage::Text(
        json!({"type":"input","data":STANDARD.encode("from second device")})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    assert!(
        matches!(timeout(Duration::from_secs(3), commands.recv()).await.unwrap(), Some(Command::Input(bytes)) if bytes == b"from second device")
    );
    // Automatic replies from the secondary emulator must not be duplicated.
    b.send(WsMessage::Text(
        json!({"type":"input","automatic":true,"data":STANDARD.encode("duplicate")})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    a.send(WsMessage::Text(
        json!({"type":"input","automatic":true,"data":STANDARD.encode("primary reply")})
            .to_string()
            .into(),
    ))
    .await
    .unwrap();
    assert!(
        matches!(timeout(Duration::from_secs(3), commands.recv()).await.unwrap(), Some(Command::Input(bytes)) if bytes == b"primary reply")
    );
    a.close(None).await.unwrap();
    b.close(None).await.unwrap();
    one.publish(b"continued while disconnected");
    let mut restored = attach(&world, &owner, &vault, &one, addr).await;
    let snapshot = next(&mut restored).await;
    let bytes = STANDARD.decode(snapshot["data"].as_str().unwrap()).unwrap();
    assert!(String::from_utf8_lossy(&bytes).contains("continued while disconnected"));
    let mut second_device = attach(&world, &owner, &vault, &one, addr).await;
    assert_eq!(next(&mut second_device).await["type"], "snapshot");
    let path = format!("/api/v1/vaults/{vault}/cloud-ssh");
    let (status, value) = world.bearer(&owner, Method::GET, &path, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(value["sessions"].as_array().unwrap().len(), 2);
    let (_, value) = world.bearer(&other, Method::GET, &path, None).await;
    assert!(value["sessions"].as_array().unwrap().is_empty());
    for method in [Method::DELETE, Method::POST] {
        let suffix = if method == Method::POST {
            "/ticket"
        } else {
            ""
        };
        let (status, _) = world
            .bearer(&other, method, &format!("{path}/{}{suffix}", one.id), None)
            .await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }
    let (status, _) = world
        .bearer(&owner, Method::DELETE, &format!("{path}/{}", one.id), None)
        .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(next(&mut restored).await["type"], "ended");
    assert_eq!(next(&mut second_device).await["type"], "ended");
    assert!(*one.stop.borrow());
    assert!(!*two.stop.borrow());
    task.abort();
    world.state.db.close().await;
}

#[test]
fn cloud_ssh_snapshot_is_ordered_and_preserves_screen_modes() {
    let (commands, _) = mpsc::channel(1);
    let room = Room {
        id: "test".into(),
        user_id: "u".into(),
        vault_id: "v".into(),
        host_id: "h".into(),
        host_name: "h".into(),
        window_name: "w".into(),
        created_at: "now".into(),
        screen: Mutex::new(Screen {
            parser: vt100::Parser::new(24, 80, 100),
            pending: PendingSequence::default(),
            running: true,
            sequence: 0,
        }),
        events: broadcast::channel(8).0,
        commands,
        stop: watch::channel(false).0,
        attachments: Arc::new(Semaphore::new(8)),
        peers: Mutex::new(Vec::new()),
    };
    room.publish(b"\x1b[31mred\x1b[0m\x1b[?2004h");
    let (snapshot, mut events) = room.snapshot();
    room.publish(b"next");
    let frame: Value = serde_json::from_str(&events.try_recv().unwrap()).unwrap();
    assert_eq!(
        frame["sequence"].as_u64().unwrap(),
        snapshot["sequence"].as_u64().unwrap() + 1
    );
    let mut restored = vt100::Parser::new(24, 80, 0);
    restored.process(&STANDARD.decode(snapshot["data"].as_str().unwrap()).unwrap());
    assert_eq!(restored.screen().contents(), "red");
    assert!(restored.screen().bracketed_paste());
    assert_eq!(restored.screen().cursor_position(), (0, 3));
}

struct Echo {
    authenticated: Arc<std::sync::atomic::AtomicUsize>,
}
impl russh::server::Handler for Echo {
    type Error = russh::Error;
    async fn auth_password(
        &mut self,
        user: &str,
        password: &str,
    ) -> Result<russh::server::Auth, Self::Error> {
        self.authenticated
            .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Ok(if user == "tester" && password == "ephemeral" {
            russh::server::Auth::Accept
        } else {
            russh::server::Auth::reject()
        })
    }
    async fn channel_open_session(
        &mut self,
        _channel: russh::Channel<russh::server::Msg>,
        reply: russh::server::ChannelOpenHandle,
        _session: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        reply.accept().await;
        Ok(())
    }
    async fn pty_request(
        &mut self,
        channel: russh::ChannelId,
        _: &str,
        _: u32,
        _: u32,
        _: u32,
        _: u32,
        _: &[(russh::Pty, u32)],
        session: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        session.channel_success(channel)?;
        Ok(())
    }
    async fn shell_request(
        &mut self,
        channel: russh::ChannelId,
        session: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        session.channel_success(channel)?;
        Ok(())
    }
    async fn data(
        &mut self,
        channel: russh::ChannelId,
        data: &[u8],
        session: &mut russh::server::Session,
    ) -> Result<(), Self::Error> {
        session.data(channel, data.to_vec())?;
        Ok(())
    }
}
#[tokio::test]
async fn cloud_ssh_real_handshake_pins_before_login_and_opens_interactive_pty() {
    let key = russh::keys::decode_secret_key(
        include_str!("../tests/fixtures/fcm_test_private.pem"),
        None,
    )
    .unwrap();
    let fingerprint = key
        .public_key()
        .fingerprint(russh::keys::HashAlg::Sha256)
        .to_string();
    let config = Arc::new(russh::server::Config {
        keys: vec![key],
        auth_rejection_time: Duration::from_millis(1),
        ..Default::default()
    });
    let authenticated = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let count = authenticated.clone();
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        loop {
            let (stream, _) = listener.accept().await.unwrap();
            let config = config.clone();
            let authenticated = count.clone();
            tokio::spawn(async move {
                if let Ok(session) =
                    russh::server::run_stream(config, stream, Echo { authenticated }).await
                {
                    let _ = session.await;
                }
            });
        }
    });
    let mut request = StartRequest {
        session_id: Uuid::new_v4().to_string(),
        host_id: Uuid::new_v4().to_string(),
        host_name: "fixture".into(),
        window_name: "one".into(),
        target_host: "127.0.0.1".into(),
        target_port: addr.port(),
        username: "tester".into(),
        fingerprint: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA".into(),
        password: Some("ephemeral".into()),
        private_key: None,
        passphrase: None,
        columns: 80,
        rows: 24,
    };
    assert!(
        timeout(Duration::from_secs(5), open_ssh(&request, addr.ip()))
            .await
            .unwrap()
            .is_err()
    );
    assert_eq!(
        authenticated.load(std::sync::atomic::Ordering::SeqCst),
        0,
        "pin must be checked before sending credentials"
    );
    request.fingerprint = fingerprint;
    let (ssh, mut channel) = timeout(Duration::from_secs(5), open_ssh(&request, addr.ip()))
        .await
        .unwrap()
        .unwrap();
    channel.data_bytes(b"real SSH PTY".to_vec()).await.unwrap();
    let output = timeout(Duration::from_secs(5), async {
        loop {
            if let Some(ChannelMsg::Data { data }) = channel.wait().await {
                return data;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(&output[..], b"real SSH PTY");
    ssh.disconnect(russh::Disconnect::ByApplication, "", "en")
        .await
        .unwrap();
    server.abort();
}

#[tokio::test]
async fn cloud_ssh_tickets_are_single_use_and_revoked_login_cannot_attach() {
    let world = World::with(|c| c.cloud_ssh_enabled = true).await;
    let owner = world.account("cloud-ticket@example.test").await;
    let vault = world.vault(&owner, &[]).await;
    let (host, _) = world.host(&vault).await;
    let (room, _rx) = room(&world, &owner, &vault, &host);
    let path = format!("/api/v1/vaults/{vault}/cloud-ssh/{}/ticket", room.id);
    let (_, response) = world
        .bearer(&owner, Method::POST, &path, Some(json!({})))
        .await;
    let token = response["ticket"].as_str().unwrap();
    let app = crate::router(world.state.clone()).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    let (mut first, _) = connect_async(format!("ws://{addr}/cloud-ssh/v1/connect"))
        .await
        .unwrap();
    first
        .send(WsMessage::Text(token.to_owned().into()))
        .await
        .unwrap();
    assert_eq!(next(&mut first).await["type"], "snapshot");
    let (mut replay, _) = connect_async(format!("ws://{addr}/cloud-ssh/v1/connect"))
        .await
        .unwrap();
    replay
        .send(WsMessage::Text(token.to_owned().into()))
        .await
        .unwrap();
    assert!(!matches!(
        timeout(Duration::from_secs(3), replay.next()).await,
        Ok(Some(Ok(WsMessage::Text(_))))
    ));
    let (_, response) = world
        .bearer(&owner, Method::POST, &path, Some(json!({})))
        .await;
    sqlx::query("UPDATE sessions SET revoked_at=? WHERE user_id=?")
        .bind(crate::now_rfc3339())
        .bind(&owner.user_id)
        .execute(&world.state.db)
        .await
        .unwrap();
    let (mut revoked, _) = connect_async(format!("ws://{addr}/cloud-ssh/v1/connect"))
        .await
        .unwrap();
    revoked
        .send(WsMessage::Text(
            response["ticket"].as_str().unwrap().to_owned().into(),
        ))
        .await
        .unwrap();
    assert!(!matches!(
        timeout(Duration::from_secs(3), revoked.next()).await,
        Ok(Some(Ok(WsMessage::Text(_))))
    ));
    first
        .send(WsMessage::Text(
            json!({"type":"input","data":STANDARD.encode("forbidden")})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    assert!(!matches!(
        timeout(Duration::from_secs(3), first.next()).await,
        Ok(Some(Ok(WsMessage::Text(_))))
    ));
    assert!(
        !*room.stop.borrow(),
        "revoking the initiating device must not end the account-owned cloud job"
    );
    server.abort();
    world.state.db.close().await;
}

#[tokio::test]
async fn cloud_ssh_actor_retains_real_pty_after_every_device_leaves() {
    let world = World::with(|c| c.cloud_ssh_enabled = true).await;
    let owner = world.account("cloud-pty@example.test").await;
    let vault = world.vault(&owner, &[]).await;
    let (host, _) = world.host(&vault).await;
    let (room, commands) = room(&world, &owner, &vault, &host);
    let key = russh::keys::decode_secret_key(
        include_str!("../tests/fixtures/fcm_test_private.pem"),
        None,
    )
    .unwrap();
    let fingerprint = key
        .public_key()
        .fingerprint(russh::keys::HashAlg::Sha256)
        .to_string();
    let config = Arc::new(russh::server::Config {
        keys: vec![key],
        ..Default::default()
    });
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let ssh_addr = listener.local_addr().unwrap();
    let peer = tokio::spawn(async move {
        let (stream, _) = listener.accept().await.unwrap();
        let ssh = russh::server::run_stream(
            config,
            stream,
            Echo {
                authenticated: Default::default(),
            },
        )
        .await
        .unwrap();
        let _ = ssh.await;
    });
    let request = StartRequest {
        session_id: room.id.clone(),
        host_id: host,
        host_name: "fixture".into(),
        window_name: "one".into(),
        target_host: "127.0.0.1".into(),
        target_port: ssh_addr.port(),
        username: "tester".into(),
        fingerprint,
        password: Some("ephemeral".into()),
        private_key: None,
        passphrase: None,
        columns: 80,
        rows: 24,
    };
    let (ssh, channel) = timeout(Duration::from_secs(5), open_ssh(&request, ssh_addr.ip()))
        .await
        .unwrap()
        .unwrap();
    let state = world.state.clone();
    let actor_room = room.clone();
    let stop = room.stop.subscribe();
    let actor = tokio::spawn(async move {
        run_ssh(&state, &actor_room, ssh, channel, commands, stop).await;
    });
    let app = crate::router(world.state.clone()).await;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let addr = listener.local_addr().unwrap();
    let web = tokio::spawn(async move {
        axum::serve(listener, app).await.unwrap();
    });
    let mut first = attach(&world, &owner, &vault, &room, addr).await;
    assert_eq!(next(&mut first).await["type"], "snapshot");
    first
        .send(WsMessage::Text(
            json!({"type":"input","data":STANDARD.encode("before leaving\r\n")})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    assert_eq!(next(&mut first).await["type"], "output");
    first.close(None).await.unwrap();
    let mut output = room.events.subscribe();
    room.commands
        .send(Command::Input(b"still running without devices".to_vec()))
        .await
        .unwrap();
    timeout(Duration::from_secs(3), output.recv())
        .await
        .unwrap()
        .unwrap();
    let mut restored = attach(&world, &owner, &vault, &room, addr).await;
    let snapshot = next(&mut restored).await;
    let data = STANDARD.decode(snapshot["data"].as_str().unwrap()).unwrap();
    assert!(String::from_utf8_lossy(&data).contains("still running without devices"));
    assert!(!actor.is_finished(), "detaching must not close SSH");
    let (status, _) = world
        .bearer(
            &owner,
            Method::DELETE,
            &format!("/api/v1/vaults/{vault}/cloud-ssh/{}", room.id),
            None,
        )
        .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(next(&mut restored).await["type"], "ended");
    timeout(Duration::from_secs(3), actor)
        .await
        .unwrap()
        .unwrap();
    web.abort();
    peer.abort();
    world.state.db.close().await;
}

#[test]
fn cloud_ssh_snapshot_restores_alt_screen_and_partial_sequences() {
    let mut screen = Screen {
        parser: vt100::Parser::new(24, 80, 100),
        pending: PendingSequence::default(),
        running: true,
        sequence: 0,
    };
    let data = b"shell\x1b[?1049happ\x1b[31";
    screen.pending.process(data);
    screen.parser.process(data);
    let mut restored = vt100::Parser::new(24, 80, 100);
    restored.process(&screen.snapshot_bytes());
    assert!(restored.screen().alternate_screen());
    restored.process(b"mred");
    assert!(restored.screen().contents().contains("red"));
    restored.process(b"\x1b[?1049l");
    assert_eq!(restored.screen().contents(), "shell");
    let mut unicode = Screen {
        parser: vt100::Parser::new(24, 80, 0),
        pending: PendingSequence::default(),
        running: true,
        sequence: 0,
    };
    let character = "云".as_bytes();
    unicode.pending.process(&character[..2]);
    unicode.parser.process(&character[..2]);
    let mut restored = vt100::Parser::new(24, 80, 0);
    restored.process(&unicode.snapshot_bytes());
    restored.process(&character[2..]);
    assert_eq!(restored.screen().contents(), "云");
}
