use super::*;

#[tokio::test]
async fn reconnect_after_suspension_reopens_dead_listeners() {
    let old = SessionHandle::new(None);
    old.bind_ports(0).await.unwrap();
    let addresses = {
        let ports = old.ports.lock().unwrap();
        let ports = ports.as_ref().unwrap();
        // Simulate losing the underlying listening sockets while suspended.
        ports.task.abort();
        ports.addresses
    };
    tokio::task::yield_now().await;
    let next = SessionHandle::new(None);
    next.inherit_ports(&old);
    next.bind_ports(addresses[0].port()).await.unwrap();
    let mut incoming = next.attach_ports(addresses[0].port()).await.unwrap();
    for (address, target) in addresses.into_iter().zip([MOSAIC, PROGRESS]) {
        let client = TcpStream::connect(address).await.unwrap();
        let (socket, port) = tokio::time::timeout(Duration::from_secs(1), incoming.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(port, target);
        assert_eq!(socket.peer_addr().unwrap(), client.local_addr().unwrap());
    }
}
