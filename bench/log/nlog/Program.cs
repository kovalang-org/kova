using NLog;
using NLog.Config;
using NLog.Layouts;
using NLog.Targets;
using NLog.Time;

TimeSource.Current = new AccurateUtcTimeSource();
var layout = new JsonLayout { IncludeEventProperties = true, SuppressSpaces = true };
layout.Attributes.Add(new JsonAttribute("time", @"${date:universalTime=true:format=yyyy-MM-ddTHH\:mm\:ss.fffZ}"));
layout.Attributes.Add(new JsonAttribute("level", "${level}"));
layout.Attributes.Add(new JsonAttribute("message", "${message}"));
var config = new LoggingConfiguration();
config.AddRule(LogLevel.Info, LogLevel.Fatal, new ConsoleTarget("err") { StdErr = true, Layout = layout }, "*", true);
LogManager.Configuration = config;
var log = LogManager.GetLogger("bench");
bool skip = args[1] == "skip";
void Run(int n)
{
    for (int id = 0; id < n; id++)
        (skip ? log.ForDebugEvent() : log.ForInfoEvent()).Message("served")
            .Property("path", "/items").Property("id", id).Property("ms", id + 0.25).Log();
}
void Mark()
{
    Console.Write('.');
    Console.Read();
}
if (args.Length > 3) { Run(int.Parse(args[3])); Mark(); }
Run(int.Parse(args[2]));
if (args.Length > 3) Mark();
