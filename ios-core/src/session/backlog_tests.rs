use super::*;

#[tokio::test(flavor = "current_thread")]
async fn queued_before_attach_is_not_forwarded() {
    let handle = SessionHandle::new(None);
    handle.bind_ports(0).await.unwrap();
    let address = ("127.0.0.1", handle.local_port());
    let attach = || handle.ports.lock().unwrap().as_ref().unwrap().attach();
    drop(attach());

    // No yield between the offline connection and reattachment. The accept
    // task has no chance to process this socket until the new route is live.
    let mut offline = std::net::TcpStream::connect(address).unwrap();
    std::io::Write::write_all(&mut offline, b"POST /action HTTP/1.1\r\n\r\n").unwrap();
    let mut next = attach();
    let online = TcpStream::connect(address).await.unwrap();
    let (sock, _) = tokio::time::timeout(Duration::from_secs(1), next.recv())
        .await
        .unwrap()
        .unwrap();
    assert_eq!(sock.peer_addr().unwrap(), online.local_addr().unwrap());
}
