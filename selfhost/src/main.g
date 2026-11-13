/*
 * main.g - the appa entry point.
 *
 * Author: u/ApparentlyPlus
 */

import "src/CLI/Program.g";

realm userspace {
    entry func Main() {
        AppaCli.Main();
    }
}
