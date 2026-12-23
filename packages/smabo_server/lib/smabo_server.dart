/// The smabo server (see src/server.dart).
library;

export 'src/control.dart' show Control, controlTopics, isStop;
export 'src/arm.dart' show ArmPlan, ArmShape, ArmSolver, ArmStep, Gripper, KeepOut, TipPose, Vec, pointings;
export 'src/mobile_robot.dart' show MobileRobot;
export 'src/joints.dart' show Joint, JointList;
export 'src/server.dart' show ClientInfo, Server, serverName;
export 'src/obstacles.dart' show BodySize, Mount, Obstacles, Toward, Way;
export 'src/origin.dart' show admit, isLocalHost, originAllowed;
export 'src/odometry.dart' show Odometry, OdomResult;
export 'src/protocol.g.dart' show ServerTables;
export 'src/gateway.dart' show WebFiles;
export 'src/mdns.dart' show MdnsResponder;
export 'src/llm/agent.dart' show Agent, AgentReply, trimHistory;
export 'src/llm/llm_client.dart' show LlmClient, LlmMessage, LlmReply, LlmError, ToolCall, dropImages, OpenAiCompatible, ClaudeMessages;
export 'src/llm/llm_config.dart' show LlmConfig, LlmConfigStore, FileLlmConfigStore, llmKinds;
export 'src/speech_input.dart' show SpeechConfig, SpeechInput, speechSources;
export 'src/llm/inbox.dart' show LlmInbox, LlmInput;
export 'src/llm/stt.dart' show Transcriber;
export 'src/llm/llm_service.dart' show LlmService;
export 'src/llm/mcp.dart' show McpServer, mcpPath;
export 'src/llm/permissions.dart' show ToolPermissions;
export 'src/llm/schema.dart' show schemaError;
export 'src/llm/senses.dart' show Senses, SenseTools;
export 'src/llm/tools.dart' show ToolExecutor, ToolDef, ToolResult, ToolHost, ToolReason, ToolImage, BuiltinTools;
export 'src/llm/motion.dart' show Motion, MotionTools;
