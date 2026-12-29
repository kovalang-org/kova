import org.apache.logging.log4j.*;
import org.apache.logging.log4j.message.MapMessage;

public class Bench {
    private static final Logger log = LogManager.getLogger();

    private static void run(Level level, int n) {
        for (int id = 0; id < n; id++) {
            log.log(level, new MapMessage<>().with("message", "served").with("path", "/items")
                    .with("id", id).with("ms", id + 0.25));
        }
    }

    private static void mark() throws Exception {
        System.out.print('.');
        System.out.flush();
        System.in.read();
    }

    public static void main(String[] args) throws Exception {
        Level level = args[1].equals("skip") ? Level.DEBUG : Level.INFO;
        if (args.length > 3) {
            run(level, Integer.parseInt(args[3]));
            mark();
        }
        run(level, Integer.parseInt(args[2]));
        if (args.length > 3) mark();
    }
}
