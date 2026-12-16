import Foundation
import NEXUSKit

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.dropFirst() == ["--terminal-graphics"] {
    await runLocalTerminalGraphicsChecks()
    if let dir = ProcessInfo.processInfo.environment["NEXUS_TEST_SSH_DIR"] {
        await runTerminalIntegration(fixtureDir: dir, graphicsOnly: true)
    }
    print("\nПроверок: \(total), ошибок: \(failures)")
    exit(failures == 0 ? 0 : 1)
}

await runUnitChecks()
await runUpdateChecks()
await runSSHUnitChecks()
await runMonitoringChecks()
await runDashboardChecks()
await runAgentChecks()
await runMetricsChecks()
await runTerminalChecks()
await runLocalTerminalGraphicsChecks()
await runSFTPChecks()
await runAdminChecks()
await runAutomationChecks()
await runAutomationChecks2()
await runSecurityChecks()
await runAIChecks()
await runAIStudioChecks()
await runAIChatChecks()
await runAIChatExtChecks()
await runAIChatSearchChecks()
await runAIChatVisualChecks()
await runAIChatExtraChecks()
await runAIProcessModelSizeChecks()
await runAIDiagnosticsChecks()
await runPerformanceChecks()
await runLocalizationScan()

if let dir = ProcessInfo.processInfo.environment["NEXUS_TEST_SSH_DIR"] {
    await runIntegrationChecks(fixtureDir: dir)
    await runTerminalIntegration(fixtureDir: dir)
    await runFilesIntegration(fixtureDir: dir)
    await runAutomationIntegration(fixtureDir: dir)
    await runAIIntegration(fixtureDir: dir)
    await runAIStudioIntegration(fixtureDir: dir)
    await runAIHubIntegration(fixtureDir: dir)
} else {
    print("\n(интеграционные проверки SSH пропущены: задайте NEXUS_TEST_SSH_DIR, см. scripts/test-sshd.sh)")
}

if let linux = ProcessInfo.processInfo.environment["NEXUS_TEST_LINUX_DIR"] {
    await runAgentIntegration(linuxDir: linux)
} else {
    print("\n(проверки агента на SSH пропущены: задайте NEXUS_TEST_LINUX_DIR, см. scripts/fake-linux-sshd.sh)")
}

print("\nПроверок: \(total), ошибок: \(failures)")
exit(failures == 0 ? 0 : 1)
