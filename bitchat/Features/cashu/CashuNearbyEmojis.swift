//
// CashuNearbyEmojis.swift
// bitchat
//
// The 256 emojis of the nearby payment check, in the order the Cashu wallet app
// uses (docs/cashu-nearby.md). Contract data: the index is what both phones agree on.
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

extension CashuNearbyEmoji {
    static let list: [CashuNearbyEmoji] = ([
        ("🐶", "Dog"), ("🐱", "Cat"), ("🐭", "Mouse"), ("🐹", "Hamster"), ("🐰", "Rabbit"), ("🦊", "Fox"), ("🐻", "Bear"), ("🐼", "Panda"),
        ("🐨", "Koala"), ("🐯", "Tiger"), ("🦁", "Lion"), ("🐮", "Cow"), ("🐷", "Pig"), ("🐸", "Frog"), ("🐵", "Monkey"), ("🐔", "Chicken"),
        ("🐧", "Penguin"), ("🐦", "Bird"), ("🦆", "Duck"), ("🦅", "Eagle"), ("🦉", "Owl"), ("🦇", "Bat"), ("🐺", "Wolf"), ("🐗", "Boar"),
        ("🐴", "Horse"), ("🦄", "Unicorn"), ("🐝", "Bee"), ("🐛", "Caterpillar"), ("🦋", "Butterfly"), ("🐌", "Snail"), ("🐞", "Ladybug"), ("🐜", "Ant"),
        ("🦂", "Scorpion"), ("🐢", "Turtle"), ("🐍", "Snake"), ("🦎", "Lizard"), ("🦖", "Dinosaur"), ("🐙", "Octopus"), ("🦑", "Squid"), ("🦐", "Shrimp"),
        ("🦀", "Crab"), ("🐠", "Fish"), ("🐬", "Dolphin"), ("🐳", "Whale"), ("🦈", "Shark"), ("🐊", "Crocodile"), ("🐆", "Leopard"), ("🦓", "Zebra"),
        ("🦍", "Gorilla"), ("🐘", "Elephant"), ("🦏", "Rhino"), ("🐪", "Camel"), ("🦒", "Giraffe"), ("🐑", "Sheep"), ("🐐", "Goat"), ("🦌", "Deer"),
        ("🦔", "Hedgehog"), ("🐉", "Dragon"), ("🦃", "Turkey"), ("🍎", "Apple"), ("🍐", "Pear"), ("🍊", "Orange"), ("🍋", "Lemon"), ("🍌", "Banana"),
        ("🍉", "Watermelon"), ("🍇", "Grapes"), ("🍓", "Strawberry"), ("🍒", "Cherries"), ("🍍", "Pineapple"), ("🥝", "Kiwi"), ("🥥", "Coconut"), ("🥑", "Avocado"),
        ("🍆", "Eggplant"), ("🥔", "Potato"), ("🥕", "Carrot"), ("🌽", "Corn"), ("🥒", "Cucumber"), ("🥦", "Broccoli"), ("🍄", "Mushroom"), ("🥜", "Peanuts"),
        ("🍞", "Bread"), ("🥐", "Croissant"), ("🥖", "Baguette"), ("🥨", "Pretzel"), ("🥞", "Pancakes"), ("🧀", "Cheese"), ("🍗", "Drumstick"), ("🥓", "Bacon"),
        ("🍔", "Burger"), ("🍟", "Fries"), ("🍕", "Pizza"), ("🌭", "Hotdog"), ("🥪", "Sandwich"), ("🌮", "Taco"), ("🌯", "Burrito"), ("🥚", "Egg"),
        ("🥗", "Salad"), ("🍿", "Popcorn"), ("🍝", "Spaghetti"), ("🍜", "Noodles"), ("🍣", "Sushi"), ("🍦", "Ice cream"), ("🍩", "Donut"), ("🍪", "Cookie"),
        ("🎂", "Cake"), ("🥧", "Pie"), ("🍫", "Chocolate"), ("🍬", "Candy"), ("🍭", "Lollipop"), ("🍯", "Honey"), ("☕", "Coffee"), ("🥛", "Milk"),
        ("🍺", "Beer"), ("🍷", "Wine"), ("🥟", "Dumpling"), ("🌞", "Sun"), ("🌙", "Moon"), ("⭐", "Star"), ("⚡", "Lightning"), ("🔥", "Fire"),
        ("💧", "Drop"), ("🌊", "Wave"), ("🌈", "Rainbow"), ("☔", "Umbrella"), ("⛄", "Snowman"), ("🌵", "Cactus"), ("🌳", "Tree"), ("🌴", "Palm"),
        ("🍀", "Clover"), ("🍁", "Leaf"), ("🌻", "Sunflower"), ("🌹", "Rose"), ("🌷", "Tulip"), ("🌸", "Blossom"), ("🌍", "Globe"), ("🌋", "Volcano"),
        ("🗻", "Mountain"), ("⛅", "Cloud"), ("🌀", "Spiral"), ("🎄", "Christmas tree"), ("⚽", "Soccer"), ("🏀", "Basketball"), ("🏈", "Football"), ("⚾", "Baseball"),
        ("🎾", "Tennis"), ("🏐", "Volleyball"), ("🎱", "Billiards"), ("🏓", "Ping pong"), ("🥊", "Boxing"), ("⛳", "Golf"), ("🎣", "Fishing"), ("🎿", "Ski"),
        ("🛷", "Sled"), ("🏆", "Trophy"), ("🥇", "Medal"), ("🎲", "Dice"), ("🎮", "Controller"), ("🎳", "Bowling"), ("🎸", "Guitar"), ("🎹", "Piano"),
        ("🎺", "Trumpet"), ("🎻", "Violin"), ("🥁", "Drum"), ("🎷", "Saxophone"), ("🎤", "Microphone"), ("🎧", "Headphones"), ("🎨", "Paint"), ("🎬", "Movie"),
        ("🎪", "Circus"), ("🎈", "Balloon"), ("🎉", "Party"), ("🎁", "Gift"), ("🎃", "Pumpkin"), ("👑", "Crown"), ("🎩", "Top hat"), ("👓", "Glasses"),
        ("👟", "Sneaker"), ("👢", "Boot"), ("👜", "Handbag"), ("🎒", "Backpack"), ("💍", "Ring"), ("💎", "Gem"), ("🔑", "Key"), ("🔒", "Lock"),
        ("🔔", "Bell"), ("🔦", "Flashlight"), ("💡", "Light bulb"), ("📷", "Camera"), ("💻", "Laptop"), ("⌚", "Watch"), ("⏰", "Alarm clock"), ("⌛", "Hourglass"),
        ("📚", "Books"), ("📌", "Pin"), ("📎", "Paperclip"), ("📦", "Box"), ("📮", "Mailbox"), ("🔨", "Hammer"), ("🔧", "Wrench"), ("🔬", "Microscope"),
        ("🔭", "Telescope"), ("📡", "Satellite dish"), ("🚪", "Door"), ("🛁", "Bathtub"), ("🚿", "Shower"), ("🏮", "Lantern"), ("⚓", "Anchor"), ("🗿", "Statue"),
        ("🏰", "Castle"), ("🏠", "House"), ("⛺", "Tent"), ("🎡", "Ferris wheel"), ("🎢", "Roller coaster"), ("🎠", "Carousel"), ("⛲", "Fountain"), ("🗼", "Tower"),
        ("🌉", "Bridge"), ("🚗", "Car"), ("🚕", "Taxi"), ("🚌", "Bus"), ("🚑", "Ambulance"), ("🚒", "Fire engine"), ("🚜", "Tractor"), ("🚲", "Bicycle"),
        ("🛴", "Scooter"), ("🚂", "Train"), ("🚁", "Helicopter"), ("🚀", "Rocket"), ("🛸", "UFO"), ("⛵", "Sailboat"), ("🛶", "Canoe"), ("🚢", "Ship"),
        ("🚦", "Traffic light"), ("🚧", "Barrier"), ("🔮", "Crystal ball"), ("🏹", "Bow and arrow"), ("👻", "Ghost"), ("👽", "Alien"), ("🤖", "Robot"), ("🧦", "Socks"),
        ("🧣", "Scarf"), ("🧤", "Gloves"), ("🧥", "Coat"), ("👕", "Shirt"), ("👖", "Jeans"), ("👗", "Dress"), ("💄", "Lipstick"), ("🎫", "Ticket"),
        ("🔋", "Battery"), ("🔌", "Plug"), ("💾", "Floppy disk"), ("💿", "Disc"), ("📺", "Television"), ("📻", "Radio"), ("🛒", "Cart"), ("🎵", "Music")
    ] as [(String, String)]).map { CashuNearbyEmoji(emoji: $0.0, label: $0.1) }
}
