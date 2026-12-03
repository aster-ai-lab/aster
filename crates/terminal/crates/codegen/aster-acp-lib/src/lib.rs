#![deny(clippy::indexing_slicing)]

mod channel;
mod common;
mod gateway;
mod goal;
mod line_reader;
mod message;
mod normalize;
mod stdin_reader;
mod transient_io;

pub use self::{
    channel::{AcpAgentChannel, AcpChannel, AcpClientChannel, acp_channels, acp_send},
    common::{
        AcpAgentRx, AcpAgentTx, AcpChannelFailure, AcpClientRx, AcpClientTx, AcpResult, AcpRxo,
        AcpTxo, acp_channel_failure, acp_internal_error,
    },
    gateway::{
        AcpAgentGatewayReceiver, AcpAgentGatewaySender, AcpClientGatewayReceiver,
        AcpClientGatewaySender, AcpGatewayReceiver, AcpGatewaySender, acp_gateway,
    },
    message::{
        AcpAgentMessage, AcpAgentMessageBox, AcpAgentMessageGeneric, AcpArgs, AcpArgsBox,
        AcpClientMessage, AcpClientMessageBox, AcpClientMessageGeneric, AcpMethod, AcpRequest,
        AcpSide, Boxed, StorageMarker, Unboxed,
    },
};

pub use self::goal::{
    ENGLISH_UI_META, GOAL_PLAN_STATUS_META, GOAL_PROGRESS_IN_STATUS_BAR_META, GoalPlanState,
    GoalPlanStatus,
};
pub use self::line_reader::LineBufferedRead;
pub use self::stdin_reader::spawn_stdin_line_reader;
pub use self::transient_io::{RetryTransientRead, RetryTransientWrite, is_transient_io};

#[doc(hidden)]
pub use self::common::compact_json;
