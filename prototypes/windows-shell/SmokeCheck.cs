using System.Runtime.InteropServices;

namespace PairFinder.Windows;

internal static class SmokeCheck
{
    public static int Run(DesktopActions desktop)
    {
        Console.WriteLine(RuntimeInformation.OSDescription);
        var fixture = Directory.CreateTempSubdirectory("pairfinder-windows-");
        try
        {
            var left = fixture.CreateSubdirectory("left pane");
            var right = fixture.CreateSubdirectory("right pane");
            var nested = left.CreateSubdirectory("Samples");
            const string name = "caf\u00e9 notes [1].txt";
            string source = Path.Combine(nested.FullName, name);
            string destination = Path.Combine(right.FullName, name);
            File.WriteAllText(source, "first copy");

            Expect(desktop.List(left.FullName) is [{ Name: "Samples", Kind: "directory" }],
                "Left pane should list its subfolder.");
            Expect(desktop.List(nested.FullName) is [{ Name: name, Kind: "file" }],
                "The subfolder should list the Unicode filename.");
            Expect(desktop.List(right.FullName).Length == 0, "The right folder should start empty.");

            DesktopActions.CopyFile(source, right.FullName);
            Expect(desktop.List(right.FullName) is [{ Name: name, Kind: "file" }],
                "The right folder should list the copy without staging entries.");
            Expect(File.ReadAllText(destination) == "first copy", "The copy lost its contents.");

            File.WriteAllText(source, "second version");
            bool refused = false;
            try
            {
                DesktopActions.CopyFile(source, right.FullName);
            }
            catch (IOException)
            {
                refused = true;
            }
            Expect(refused, "A copy with an existing destination should fail.");
            Expect(File.ReadAllText(destination) == "first copy", "The destination was overwritten.");
            Expect(File.ReadAllText(source) == "second version", "The source was removed or changed.");
            Console.WriteLine("Folder listings, file copy, and collision handling passed.");
            return 0;
        }
        finally
        {
            fixture.Delete(recursive: true);
        }
    }

    private static void Expect(bool passed, string message)
    {
        if (!passed)
            throw new InvalidOperationException(message);
    }
}
