use super::*;
use tokio::time::timeout;

#[tokio::test]
async fn transport_drop_closes_idle_web_socket() {
    let listener = bind(0).await.unwrap();
    let mut client = TcpStream::connect(listener.local_addr().unwrap())
        .await
        .unwrap();
    let (stream, _) = listener.accept().await.unwrap();
    let streams: Streams = Arc::default();
    let (tx, mut rx) = mpsc::unbounded_channel();
    open_stream(stream, MOSAIC, 1, &streams, &tx);
    assert!(matches!(rx.recv().await.unwrap().kind, FrameType::Open));
    drop(streams);
    drop(rx);
    let mut buffer = [0; 1];
    let read = timeout(Duration::from_secs(1), client.read(&mut buffer)).await;
    assert!(
        matches!(read, Ok(Ok(0)) | Ok(Err(_))),
        "stale WebSocket still open"
    );
}
