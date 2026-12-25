use crate::{
    ClientEvent, DeviceConfig, client,
    runner::{emit, peer_at},
    tunnel::{ClientBridge, serve_stream},
};
use anyhow::{Result, bail};
use futures::StreamExt;
use libp2p::{
    Multiaddr, StreamProtocol,
    core::multiaddr::Protocol,
    identify, relay,
    swarm::{
        SwarmEvent,
        dial_opts::{DialOpts, PeerCondition},
    },
};
use serde_json::json;
use std::{
    collections::{HashMap, HashSet},
    time::Duration,
};

fn helper_addresses(saved: Multiaddr) -> Vec<Multiaddr> {
    let mut addresses = vec![saved.clone()];
    let mut parts = saved.iter();
    if let (
        Some(host),
        Some(Protocol::Udp(port)),
        Some(Protocol::QuicV1),
        Some(Protocol::P2p(peer)),
        None,
    ) = (
        parts.next(),
        parts.next(),
        parts.next(),
        parts.next(),
        parts.next(),
    ) {
        // An existing ticket can try TCP on the same port without changing the pinned helper.
        addresses.push(
            Multiaddr::empty()
                .with(host)
                .with(Protocol::Tcp(port))
                .with(Protocol::P2p(peer)),
        );
    }
    addresses
}

#[cfg(any(target_os = "ios", test))]
pub(crate) async fn resolve_helper(saved: Multiaddr) -> Result<Vec<Multiaddr>> {
    let mut parts = saved.iter();
    let (name, ipv4) = match parts.next() {
        Some(Protocol::Dns(name)) => (name, None),
        Some(Protocol::Dns4(name)) => (name, Some(true)),
        Some(Protocol::Dns6(name)) => (name, Some(false)),
        _ => return Ok(vec![saved]),
    };
    let sockets = tokio::time::timeout(
        Duration::from_secs(5),
        tokio::net::lookup_host((name.as_ref(), 0)),
    )
    .await??;
    let mut addresses = Vec::new();
    for socket in sockets {
        if ipv4.is_some_and(|ipv4| ipv4 != socket.is_ipv4()) {
            continue;
        }
        let mut address = Multiaddr::from(socket.ip());
        for part in saved.iter().skip(1) {
            address.push(part);
        }
        if !addresses.contains(&address) {
            addresses.push(address);
        }
    }
    if addresses.is_empty() {
        bail!("The connection setup helper hostname did not resolve to a usable address");
    }
    Ok(addresses)
}

pub(crate) async fn run(config: DeviceConfig, helper: Multiaddr, host: bool) -> Result<bool> {
    let expected = config.expected.parse()?;
    let helper_peer =
        peer_at(&helper).ok_or_else(|| anyhow::anyhow!("Helper identity is missing"))?;
    if helper_peer == expected {
        bail!("Setup helper must be separate from paired device");
    }
    #[cfg(target_os = "ios")]
    let helper_candidates = resolve_helper(helper)
        .await?
        .into_iter()
        .flat_map(helper_addresses)
        .collect::<Vec<_>>();
    #[cfg(not(target_os = "ios"))]
    let helper_candidates = helper_addresses(helper);
    let mut swarm = client(config.identity()?, Some(expected), false)?;
    swarm.listen_on("/ip4/0.0.0.0/tcp/0".parse()?)?;
    swarm.listen_on("/ip4/0.0.0.0/udp/0/quic-v1".parse()?)?;
    let mut control = swarm.behaviour().streams.control();
    // The phone does not accept reverse service requests.
    let mut incoming = if host {
        Some(control.accept(StreamProtocol::new("/trunkline/forward/1"))?)
    } else {
        None
    };
    let mut flows = tokio::task::JoinSet::new();
    let mut bridge = None;
    let mut direct = HashSet::new();
    let mut relayed = HashSet::new();
    let mut reserved = false;
    let mut helper_connections: HashMap<_, Multiaddr> = HashMap::new();
    let mut helper_dials = HashSet::new();
    let mut helper_observations = HashSet::new();
    let started = tokio::time::Instant::now();
    let mut next_attempt = started;
    let mut helper_observation_deadline = started;
    let mut attempts: u32 = 0;
    let mut tick = tokio::time::interval(Duration::from_millis(200));
    emit("session_starting", json!({"host":host,"direct_only":true}));
    // Keep the listener registered across select iterations. Recreating
    // ctrl_c() can lose a signal between dropping and resubscribing.
    let mut interrupt = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())?;
    loop {
        tokio::select! {
            _=tick.tick()=>{
                if crate::native::cancelled(){break;}
                if !host && direct.is_empty() && started.elapsed()>=Duration::from_secs(45) {
                    bail!("Couldn’t reach your Mac. Check that it is awake, online and sharing. These networks may block a direct connection. Tap Connect to retry.");
                }
                let now = tokio::time::Instant::now();
                let helper_address = helper_connections.values().next().cloned();
                let observations_ready = now >= helper_observation_deadline ||
                    (helper_dials.is_empty() && helper_observations.len() == helper_connections.len());
                let needs_setup = direct.is_empty() &&
                    (helper_address.is_none() || (observations_ready && ((host && !reserved) || (!host && relayed.is_empty()))));
                if needs_setup && (host || attempts < 5) && tokio::time::Instant::now() >= next_attempt {
                    attempts = attempts.saturating_add(1);
                    // A client gets five setup attempts, spaced by 2, 4, 8
                    // and 16 seconds, within one non-renewable deadline.
                    // The host remains available and caps its delay at 30s.
                    let delay = Duration::from_secs(2_u64.pow(attempts.min(5)).min(if host { 30 } else { 16 }));
                    next_attempt=tokio::time::Instant::now()+delay;
                    if !host { emit("setup_attempt", json!({"attempt":attempts,"maximum_attempts":5,"next_delay_seconds":if attempts < 5 {Some(delay.as_secs())} else {None}})); }
                    if let Some(address) = &helper_address {
                        let circuit = address.clone().with(Protocol::P2pCircuit);
                        if host {
                            let _ = swarm.listen_on(circuit);
                        } else {
                            let _ = swarm.dial(circuit.with(Protocol::P2p(expected)));
                        }
                    } else if helper_dials.is_empty() {
                        // A multi-address dial cancels its other transports as soon as one wins.
                        // Observe each working transport so both peers can exchange compatible addresses.
                        for candidate in &helper_candidates {
                            let dial = DialOpts::peer_id(helper_peer).condition(PeerCondition::Always)
                                .addresses(vec![candidate.clone()]).build();
                            let id = dial.connection_id();
                            if swarm.dial(dial).is_ok() { helper_dials.insert(id); }
                        }
                    }
                }
            },
            _=interrupt.recv()=>break,
            Some((peer,stream))=async {match incoming.as_mut(){Some(s)=>s.next().await,None=>std::future::pending().await}}=>{
                if peer==expected && flows.len()<64 {flows.spawn(async move{if let Err(e)=serve_stream(stream).await {emit("service_closed",json!({"reason":e.to_string()}));}});}
            },
            _=flows.join_next(),if !flows.is_empty()=>{},
            event=swarm.select_next_some()=>match event {
                SwarmEvent::Behaviour(ClientEvent::Identify(identify::Event::Received{peer_id,connection_id,info,..})) if peer_id==helper_peer=>{
                    let transport = if info.observed_addr.iter().any(|part| part == Protocol::QuicV1) { "quic" } else { "tcp" };
                    crate::record_helper_observation(&mut swarm,info.observed_addr);
                    if helper_connections.contains_key(&connection_id) && helper_observations.insert(connection_id) {
                        emit("helper_observed", json!({"transport":transport}));
                    }
                },
                SwarmEvent::Behaviour(ClientEvent::Relay(relay::client::Event::ReservationReqAccepted{..}))=>{
                    reserved=true;
                    if host { attempts=0;next_attempt=tokio::time::Instant::now(); }
                    emit("remote_waiting",json!({"helper":helper_connections.values().next().map(ToString::to_string)}));
                },
                SwarmEvent::ListenerClosed{addresses,..}=>{if addresses.iter().any(|a|a.iter().any(|p|p==Protocol::P2pCircuit)){reserved=false;}},
                SwarmEvent::ConnectionEstablished{peer_id,connection_id,endpoint,..}=>{
                    if peer_id==helper_peer {
                        helper_dials.remove(&connection_id);
                        if helper_connections.is_empty() {
                            let now = tokio::time::Instant::now();
                            next_attempt = now;
                            // A single working transport is enough to proceed on restricted networks.
                            helper_observation_deadline = now + Duration::from_millis(800);
                        }
                        let mut address = endpoint.get_remote_address().clone();
                        if peer_at(&address).is_none() {
                            address.push(Protocol::P2p(helper_peer));
                        }
                        helper_connections.insert(connection_id, address);
                    }
                    if peer_id==expected {
                        if endpoint.is_relayed(){relayed.insert(connection_id);}else{
                            direct.insert(connection_id);
                            for id in relayed.drain(){swarm.close_connection(id);}
                            if !host && bridge.is_none(){bridge=Some(ClientBridge::start(control.clone(),expected).await?);}
                            emit("tunnel_ready",json!({"direct_only":true,"host":host}));
                        }
                    }
                },
                SwarmEvent::ConnectionClosed{peer_id,connection_id,num_established,..}=>{
                    if peer_id==helper_peer {
                        helper_connections.remove(&connection_id);
                        helper_observations.remove(&connection_id);
                        if num_established==0 { reserved=false; }
                    }
                    relayed.remove(&connection_id);
                    if direct.remove(&connection_id)&&direct.is_empty(){
                        bridge=None;flows.abort_all();emit("tunnel_lost",json!({"retry":true}));
                        if !host {bail!("Direct connection lost. Reconnect to your Mac.");}
                    }
                },
                SwarmEvent::Behaviour(ClientEvent::Dcutr(e))=>{
                    emit("hole_punch",json!({"success":e.result.is_ok()}));
                    // A failed hole punch leaves a setup-only circuit behind.
                    // Retire it so it cannot suppress the next bounded attempt.
                    if !host && e.result.is_err() && direct.is_empty() {
                        for id in relayed.drain(){swarm.close_connection(id);}
                    }
                },
                SwarmEvent::OutgoingConnectionError{connection_id,error,..}=>{
                    helper_dials.remove(&connection_id);
                    emit("setup_retry",json!({"reason":error.to_string()}));
                },
                _=>{},
            }
        }
    }
    drop(bridge);
    flows.abort_all();
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    use libp2p::PeerId;

    #[tokio::test]
    async fn numeric_helper_addresses_need_no_dns_lookup() {
        let peer = PeerId::random();
        let saved = format!("/ip4/192.0.2.1/udp/4001/quic-v1/p2p/{peer}");
        let resolved = resolve_helper(saved.parse().unwrap()).await.unwrap();
        assert_eq!(resolved, vec![saved.parse::<Multiaddr>().unwrap()]);
    }

    #[tokio::test]
    async fn hostname_helper_uses_system_resolution_and_keeps_its_identity() {
        let peer = PeerId::random();
        let saved = format!("/dns4/localhost/udp/4001/quic-v1/p2p/{peer}");
        let resolved = resolve_helper(saved.parse().unwrap()).await.unwrap();
        assert!(
            resolved.contains(
                &format!("/ip4/127.0.0.1/udp/4001/quic-v1/p2p/{peer}")
                    .parse()
                    .unwrap()
            )
        );
        assert!(resolved.iter().all(|address| matches!(
            address.iter().next(),
            Some(Protocol::Ip4(_))
        ) && peer_at(address) == Some(peer)));
    }
}
