using nietras.SeparatedValues;
using System.Text;

const int buffer = 65536;
var path = args[1];
long rows = 0, total = 0;
if (args[0] == "write")
{
    var pairs = int.Parse(args[2]);
    var header = args[3..9];
    var data = args[9..].Chunk(6).ToArray();
    using var stream = new StreamWriter(path, false, new UTF8Encoding(false), buffer / 2);
    using var writer = Sep.New(',').Writer().Strict().To(stream);
    writer.Header.Add(header);
    for (int i = 0; i < pairs; i++)
        foreach (var cells in data)
        {
            using var row = writer.NewRow();
            for (int j = 0; j < cells.Length; j++) row[j].Set(cells[j]);
            rows++;
            total += cells.Length;
        }
}
else
{
    bool lengths = args[0] == "lengths";
    bool filter = args[0] == "filter";
    using var stream = new StreamReader(path, Encoding.UTF8, true, buffer);
    using var reader = Sep.New(',').Reader(o => o with { InitialBufferLength = buffer / 2, Unescape = filter || lengths }).From(stream);
    int col = filter ? reader.Header.IndexOf(args[2]) : 0;
    foreach (var row in reader)
    {
        rows++;
        if (lengths)
        {
            for (int i = 0; i < row.ColCount; i++) total += row[i].Span.Length;
        }
        else if (!filter) total += row.ColCount;
        else if (row[col].Span.SequenceEqual(args[3])) total++;
    }
}
Console.WriteLine($"{rows} {total}");
