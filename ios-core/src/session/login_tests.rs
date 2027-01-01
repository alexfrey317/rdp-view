use super::*;
use ironrdp_pdu::rdp::session_info::{
    LogonErrorNotificationData as Data, LogonErrorNotificationDataErrorCode as Code,
    LogonErrorNotificationType as Kind, LogonErrorsInfo,
};

#[test]
fn login_denial_stops_before_eof() {
    let check = |error_type, error_data| {
        check_session_status(ActiveStageOutput::LogonErrors(LogonErrorsInfo {
            error_type,
            error_data,
        }))
    };
    assert!(check(Kind::SessionContinue, Data::SessionId(0)).is_ok());
    assert!(check(Kind::NtStatus(0), Data::ErrorCode(Code::Warning)).is_ok());
    assert!(check(Kind::AccessDenied, Data::ErrorCode(Code::FailedBadPassword)).is_err());
    assert!(check(Kind::NtStatus(0xc000006d), Data::ErrorCode(Code::FailedOther)).is_err());
    assert!(check(Kind::NoPermission, Data::SessionId(1)).is_err());
}
