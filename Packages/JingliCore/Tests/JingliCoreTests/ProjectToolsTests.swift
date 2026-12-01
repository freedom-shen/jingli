import XCTest
@testable import JingliCore
@testable import JingliAgent

/// 助手现在能在聊天里建项目、往项目里加任务。
final class ProjectToolsTests: XCTestCase {

    private final class ScriptedProvider: ModelProvider, @unchecked Sendable {
        private var responses: [ModelResponse]
        private(set) var seen: [[ChatMessage]] = []

        init(_ responses: [ModelResponse]) { self.responses = responses }

        func complete(messages: [ChatMessage], tools: [ToolSpec]) async throws -> ModelResponse {
            seen.append(messages)
            if responses.isEmpty { return ModelResponse(text: "好了", toolCalls: []) }
            return responses.removeFirst()
        }
    }

    private func makeAgent(_ responses: [ModelResponse]) throws
        -> (JingliAgent, WorkspaceStore, ScriptedProvider) {
        let database = try JingliDatabase.inMemory()
        let store = WorkspaceStore(database: database)
        let router = AgentCommandRouter(database: database, focus: nil, onChange: nil, actor: "test")
        let provider = ScriptedProvider(responses)
        let agent = JingliAgent(provider: provider, runner: ToolRunner(router: router))
        return (agent, store, provider)
    }

    func testCatalogExposesProjectCreation() throws {
        let spec = try XCTUnwrap(ToolCatalog.spec(named: "project_add"))
        XCTAssertEqual(spec.method, "project.create")
        let properties = try XCTUnwrap(spec.schema["properties"] as? [String: Any])
        XCTAssertNotNil(properties["name"])
        XCTAssertNotNil(properties["color"])

        let listSpec = try XCTUnwrap(ToolCatalog.spec(named: "task_list"))
        let listProperties = try XCTUnwrap(listSpec.schema["properties"] as? [String: Any])
        XCTAssertNotNil(listProperties["projectId"], "要能按项目看任务")
    }

    func testAgentCreatesProjectThenAddsTasksIntoIt() async throws {
        let projectCall = ModelToolCall(
            id: "p1",
            name: "project_add",
            argumentsJSON: #"{"name":"鸿蒙剩余功能补充实现","description":"补齐鸿蒙端剩余能力","color":"amber"}"#
        )
        let firstTask = ModelToolCall(
            id: "t1",
            name: "task_add",
            argumentsJSON: #"{"title":"USB 调试","project":"鸿蒙剩余功能补充实现","lane":"main","estimate":2}"#
        )
        let secondTask = ModelToolCall(
            id: "t2",
            name: "task_add",
            argumentsJSON: #"{"title":"埋点改造","project":"鸿蒙剩余功能补充实现","lane":"main"}"#
        )

        let (agent, store, _) = try makeAgent([
            ModelResponse(text: nil, toolCalls: [projectCall]),
            ModelResponse(text: nil, toolCalls: [firstTask]),
            ModelResponse(text: nil, toolCalls: [secondTask]),
            ModelResponse(text: "建好项目「鸿蒙剩余功能补充实现」，加了 2 件主线任务。", toolCalls: []),
        ])

        let reply = try await agent.send("新建一个项目「鸿蒙剩余功能补充实现」，往里面加 USB 调试和埋点改造")
        XCTAssertTrue(reply.text.contains("鸿蒙剩余功能补充实现"))

        let project = try XCTUnwrap(store.listProjects().first { $0.name == "鸿蒙剩余功能补充实现" })
        XCTAssertEqual(project.color, "amber")

        let tasks = try store.tasks(projectID: project.id)
        XCTAssertEqual(Set(tasks.map(\.title)), ["USB 调试", "埋点改造"])
        XCTAssertTrue(tasks.allSatisfy { $0.lane == "main" })
        XCTAssertEqual(tasks.first { $0.title == "USB 调试" }?.estimate, 2)
        XCTAssertEqual(tasks.first { $0.title == "USB 调试" }?.plannedDate, nil, "项目任务不该自动进今天")

        XCTAssertEqual(reply.toolCalls.map(\.name), ["project_add", "task_add", "task_add"])
        XCTAssertTrue(reply.toolCalls.allSatisfy(\.ok))
    }

    func testTemporaryTaskCannotBeAttachedToProject() async throws {
        let call = ModelToolCall(
            id: "t1",
            name: "task_add",
            argumentsJSON: #"{"title":"挂错的任务","project":"工作","lane":"temporary"}"#
        )
        let (agent, store, _) = try makeAgent([
            ModelResponse(text: nil, toolCalls: [call]),
            ModelResponse(text: "这条被拒了", toolCalls: []),
        ])
        _ = try store.createProject(name: "工作")

        let reply = try await agent.send("加一件临时任务到工作里")
        XCTAssertEqual(reply.toolCalls.count, 1)
        XCTAssertFalse(reply.toolCalls[0].ok, "临时任务挂项目应该失败，让模型自己纠回来")
        XCTAssertTrue(reply.toolCalls[0].output.contains("项目里的任务只能是主线"))
        XCTAssertTrue(try store.listTasks(includeDone: true).isEmpty)
    }

    func testTaskListFiltersByProject() async throws {
        let (_, store, _) = try makeAgent([])
        let project = try store.createProject(name: "项目甲")
        _ = try store.createTask(title: "甲任务", projectID: project.id, lane: "main")
        _ = try store.createTask(title: "临时任务", lane: "temporary")

        let router = AgentCommandRouter(database: store.database, focus: nil, onChange: nil, actor: "test")
        let runner = ToolRunner(router: router)
        let result = runner.run(
            name: "task_list",
            argumentsJSON: #"{"projectId":"\#(project.id)"}"#
        )
        XCTAssertTrue(result.ok)
        XCTAssertTrue(result.output.contains("甲任务"))
        XCTAssertFalse(result.output.contains("临时任务"))
    }
}
