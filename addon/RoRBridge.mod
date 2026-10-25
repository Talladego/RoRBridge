<?xml version="1.0" encoding="UTF-8"?>
<ModuleFile xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
    <UiMod name="RoRBridge" version="0.2" date="11/04/2026">
        <Author name="Talladego" />
        <Description text="MCP file IPC bridge: /script, bags, chat, StockPiler3 snapshot ops. https://github.com/Talladego/RoRBridge" />

        <VersionSettings gameVersion="1.4.8" windowsVersion="1.0" savedVariablesVersion="1.0" />

        <Dependencies>
            <Dependency name="EA_ChatWindow" optional="true" />
            <Dependency name="LibSlash" optional="true" />
        </Dependencies>

        <SavedVariables>
            <SavedVariable name="RoRBridgeSaved" global="true" />
        </SavedVariables>

        <Files>
            <File name="RoRBridge.lua" />
            <File name="RoRBridge.xml" />
        </Files>

        <OnInitialize>
            <CallFunction name="RoRBridge.OnInitialize" />
        </OnInitialize>

        <OnUpdate>
            <CallFunction name="RoRBridge.OnUpdate" />
        </OnUpdate>

        <OnShutdown>
            <CallFunction name="RoRBridge.OnShutdown" />
        </OnShutdown>
    </UiMod>
</ModuleFile>
