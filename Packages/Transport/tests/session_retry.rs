use futures::StreamExt;
use libp2p::{PeerId, core::multiaddr::Protocol, swarm::SwarmEvent};
use std::{
    io::{BufRead, BufReader},
    path::PathBuf,
    process::{Child, Command, Stdio},
    sync::mpsc,
    time::{Duration, Instant},
};

struct Session {
    child: Child,
    directory: Option<PathBuf>,
}
impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(directory) = &self.directory {
            let _ = std::fs::remove_dir_all(directory);
        }
    }
}

// Exercise the shipped session command, not a second implementation of its
// retry policy. The offline helper uses only loopback and temporary identities.
fn offline_session(mode: &str) -> (Session, mpsc::Receiver<(Instant, String)>) {
    let socket = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let port = socket.local_addr().unwrap().port();
    drop(socket);
    let helper = format!("/ip4/127.0.0.1/tcp/{port}/p2p/{}", PeerId::random());
    let directory = pair();
    let (mut session, events) = start_session(mode, &helper, directory.join("phone.json"));
    session.directory = Some(directory);
    (session, events)
}

fn pair() -> PathBuf {
    let directory = std::env::temp_dir().join(format!("trunkline-retry-{}", PeerId::random()));
    trunkline_p2p_probe::pair(&directory).unwrap();
    directory
}

fn start_session(
    mode: &str,
    helper: &str,
    config: PathBuf,
) -> (Session, mpsc::Receiver<(Instant, String)>) {
    let child = Command::new(env!("CARGO_BIN_EXE_trunkline-p2p-probe"))
        .args(["session", "--config"])
        .arg(config)
        .args(["--helper", helper, "--mode", mode])
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let mut session = Session {
        child,
        directory: None,
    };
    let output = session.child.stdout.take().unwrap();
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        for line in BufReader::new(output).lines().map_while(Result::ok) {
            if tx.send((Instant::now(), line)).is_err() {
                break;
            }
        }
    });
    (session, rx)
}

#[tokio::test]
async fn away_setup_observes_both_helper_transports_when_available() {
    let mut helper = trunkline_p2p_probe::local_helper().unwrap();
    let peer = *helper.local_peer_id();
    helper
        .listen_on("/ip4/127.0.0.1/tcp/0".parse().unwrap())
        .unwrap();
    let tcp = loop {
        if let SwarmEvent::NewListenAddr { address, .. } = helper.select_next_some().await {
            break address;
        }
    };
    let Some(Protocol::Tcp(port)) = tcp.iter().last() else {
        panic!("Expected TCP listener")
    };
    let quic = format!("/ip4/127.0.0.1/udp/{port}/quic-v1");
    helper.listen_on(quic.parse().unwrap()).unwrap();
    helper.add_external_address(tcp);
    loop {
        if let SwarmEvent::NewListenAddr { address, .. } = helper.select_next_some().await {
            if address.to_string() == quic {
                helper.add_external_address(address);
                break;
            }
        }
    }
    let helper_task = tokio::spawn(async move { while helper.next().await.is_some() {} });
    tokio::task::spawn_blocking(move || {
        let directory = pair();
        let (mut session, events) = start_session(
            "listen",
            &format!("{quic}/p2p/{peer}"),
            directory.join("mac.json"),
        );
        session.directory = Some(directory);
        let deadline = Instant::now() + Duration::from_secs(4);
        let mut observations = std::collections::HashSet::new();
        while let Ok((_, line)) = events.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            let event: serde_json::Value = serde_json::from_str(&line).unwrap();
            if event["event"] == "helper_observed" {
                observations.insert(event["details"]["transport"].as_str().unwrap().to_owned());
            }
            if event["event"] == "remote_waiting" { break; }
        }
        assert!(observations.contains("tcp") && observations.contains("quic"),
            "The Mac should collect TCP and QUIC observations before accepting setup: {observations:?}");
    }).await.unwrap();
    helper_task.abort();
}

#[tokio::test]
async fn saved_quic_address_can_set_up_a_direct_session_through_a_tcp_only_helper() {
    let mut helper = trunkline_p2p_probe::local_helper().unwrap();
    let peer = *helper.local_peer_id();
    helper
        .listen_on("/ip4/127.0.0.1/tcp/0".parse().unwrap())
        .unwrap();
    let port = loop {
        if let SwarmEvent::NewListenAddr { mut address, .. } = helper.select_next_some().await {
            helper.add_external_address(address.clone());
            if let Some(Protocol::Tcp(port)) = address.pop() {
                break port;
            }
        }
    };
    let helper_task = tokio::spawn(async move { while helper.next().await.is_some() {} });
    let ticket = format!("/ip4/127.0.0.1/udp/{port}/quic-v1/p2p/{peer}");
    tokio::task::spawn_blocking(move || {
        let directory = pair();
        let (mut host, events) = start_session("listen", &ticket, directory.join("mac.json"));
        let phone_config = directory.join("phone.json");
        host.directory = Some(directory);
        let (_, reservation) = wait_for(&events, "remote_waiting");
        assert_eq!(
            reservation["details"]["helper"],
            format!("/ip4/127.0.0.1/tcp/{port}/p2p/{peer}")
        );
        let (_phone, phone_events) = start_session("dial", &ticket, phone_config);
        let (initial, _) = wait_for(&phone_events, "setup_attempt");
        let (circuit, _) = wait_for(&phone_events, "setup_attempt");
        assert!(
            circuit.duration_since(initial) < Duration::from_millis(1800),
            "A successful helper connection should start direct setup without waiting for retry backoff"
        );
        // A simultaneous TCP open can hit EADDRINUSE on one peer. The other
        // dial has a 10s timeout before DCUtR retries. Keep the fast setup
        // assertion above and give both ends one shared recovery deadline.
        let deadline = circuit + Duration::from_secs(15);
        for (rx, host_side) in [(&events, true), (&phone_events, false)] {
            let (at, ready) = wait_until(rx, "tunnel_ready", deadline);
            assert!(at <= deadline);
            assert_eq!(ready["details"]["direct_only"], true);
            assert_eq!(ready["details"]["host"], host_side);
        }
    })
    .await
    .unwrap();
    helper_task.abort();
}

fn wait_for(
    events: &mpsc::Receiver<(Instant, String)>,
    expected: &str,
) -> (Instant, serde_json::Value) {
    wait_until(events, expected, Instant::now() + Duration::from_secs(8))
}

fn wait_until(
    events: &mpsc::Receiver<(Instant, String)>,
    expected: &str,
    deadline: Instant,
) -> (Instant, serde_json::Value) {
    let mut received = Vec::new();
    while let Ok((at, line)) =
        events.recv_timeout(deadline.saturating_duration_since(Instant::now()))
    {
        let event: serde_json::Value = serde_json::from_str(&line).unwrap();
        if event["event"] == expected {
            return (at, event);
        }
        received.push(line);
    }
    panic!("Expected {expected}, received {received:?}");
}

#[test]
fn unreachable_helper_backs_off_and_exits_without_manual_cancellation() {
    let (mut session, rx) = offline_session("dial");
    let started = Instant::now();
    let mut attempts = Vec::new();
    loop {
        let remaining = Duration::from_secs(48).saturating_sub(started.elapsed());
        match rx.recv_timeout(remaining) {
            Ok((at, line)) => {
                let value: serde_json::Value = serde_json::from_str(&line).unwrap();
                if value["event"] == "setup_attempt" {
                    attempts.push(at);
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(mpsc::RecvTimeoutError::Timeout) => {
                panic!("Unreachable Mac left the session connecting beyond its setup budget")
            }
        }
    }
    assert!(
        !session.child.wait().unwrap().success(),
        "An unreachable Mac must report failure"
    );
    assert_eq!(
        attempts.len(),
        5,
        "Retries must be bounded, not loop forever"
    );
    for (interval, minimum) in attempts.windows(2).zip([2.0, 4.0, 8.0, 16.0]) {
        let seconds = interval[1].duration_since(interval[0]).as_secs_f64();
        assert!(
            seconds >= minimum - 0.3 && seconds < minimum + 1.5,
            "Expected exponential backoff near {minimum}s, got {seconds}s"
        );
    }
    assert!(started.elapsed() < Duration::from_secs(48));
}

#[test]
fn cancellation_stops_backoff_without_waiting_for_the_deadline() {
    // Repeat the event-loop boundary where a replaced SIGINT listener lost cancellation.
    for _ in 0..8 {
        let (mut session, rx) = offline_session("dial");
        loop {
            let (_, line) = rx.recv_timeout(Duration::from_secs(3)).unwrap();
            let event: serde_json::Value = serde_json::from_str(&line).unwrap();
            if event["event"] == "setup_retry" {
                break;
            }
        }
        assert!(
            Command::new("kill")
                .args(["-INT", &session.child.id().to_string()])
                .status()
                .unwrap()
                .success()
        );
        let deadline = Instant::now() + Duration::from_secs(2);
        loop {
            match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok((_, line)) => {
                    let event: serde_json::Value = serde_json::from_str(&line).unwrap();
                    assert_ne!(
                        event["event"], "setup_attempt",
                        "Cancellation started another retry"
                    );
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(_) => panic!("Cancellation left the worker running"),
            }
        }
        assert!(session.child.wait().unwrap().success());
    }
}

#[test]
fn host_keeps_listening_after_the_client_setup_deadline() {
    let (mut session, rx) = offline_session("listen");
    let started = Instant::now();
    while started.elapsed() < Duration::from_secs(46) {
        assert!(
            session.child.try_wait().unwrap().is_none(),
            "Client timeout stopped host availability"
        );
        match rx.recv_timeout(Duration::from_millis(200)) {
            Err(mpsc::RecvTimeoutError::Disconnected) => panic!("Host worker exited"),
            _ => {}
        }
    }
    assert!(session.child.try_wait().unwrap().is_none());
}
